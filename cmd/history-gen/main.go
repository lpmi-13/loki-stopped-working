// Command history-gen pushes shop logs to Loki's push API.
//
//	history-gen history -url U [-days 30] [-end RFC3339] [-seed N]
//	    Push <days> days of logs that end at <end>, at the services' live rate,
//	    with the stream labels Alloy gives the live pods. Used once, while the
//	    image is built, to bake the volume's history.
//	history-gen burst -url U -pod P [-service payments] [-max 2m]
//	    Push current logs of one service as fast as Loki accepts them, until
//	    pushes keep failing, <max> passes, or the process is stopped.
//	history-gen canary -url U -pod P -service S -token T
//	    Push one log line that carries <token> and print its timestamp in ns.
//
// Labels: {namespace="shop", app, container, pod, stream="stdout"}, the same
// set the Alloy pipeline in platform/alloy/values.yaml produces.
package main

import (
	"bytes"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"math/rand/v2"
	"net/http"
	"os"
	"os/signal"
	"strconv"
	"sync"
	"syscall"
	"time"

	"lokilab/internal/shoplog"
)

type stream struct {
	Stream map[string]string `json:"stream"`
	Values [][2]string       `json:"values"`
}

var client = &http.Client{Timeout: 60 * time.Second}

func labels(service, pod string) map[string]string {
	return map[string]string{
		"namespace": "shop",
		"app":       service,
		"container": service,
		"pod":       pod,
		"stream":    "stdout",
	}
}

func push(url string, streams []stream) error {
	body, err := json.Marshal(map[string]any{"streams": streams})
	if err != nil {
		return err
	}
	resp, err := client.Post(url+"/loki/api/v1/push", "application/json", bytes.NewReader(body))
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode/100 != 2 {
		msg, _ := io.ReadAll(io.LimitReader(resp.Body, 512))
		return fmt.Errorf("push: %s: %s", resp.Status, bytes.TrimSpace(msg))
	}
	return nil
}

// pushRetry retries a failing push a few times, for the bake, where Loki
// sometimes asks a fast client to slow down.
func pushRetry(url string, streams []stream) error {
	var err error
	for attempt := 0; attempt < 8; attempt++ {
		if err = push(url, streams); err == nil {
			return nil
		}
		time.Sleep(time.Duration(attempt+1) * 500 * time.Millisecond)
	}
	return err
}

// podName returns the name the service's pod had at time t. Every service is
// redeployed about once a week, and its pod restarts now and then in between.
func podName(seed uint64, service string, t time.Time) string {
	week := t.Unix() / (7 * 86400)
	day := t.Unix() / 86400
	rs := rand.New(rand.NewPCG(seed, uint64(week)*31+uint64(len(service))))
	hash := fmt.Sprintf("%x", rs.Uint64())[:9]
	restarts := rand.New(rand.NewPCG(seed+1, uint64(day)*17+uint64(len(service))))
	if restarts.IntN(3) != 0 {
		day = week * 7 // most days keep the pod from the last deploy
	}
	ps := rand.New(rand.NewPCG(seed+2, uint64(day)*13+uint64(len(service))))
	const alphabet = "bcdfghjklmnpqrstvwxz2456789"
	suffix := make([]byte, 5)
	for i := range suffix {
		suffix[i] = alphabet[ps.IntN(len(alphabet))]
	}
	return fmt.Sprintf("%s-%s-%s", service, hash, suffix)
}

func history(args []string) {
	fs := flag.NewFlagSet("history", flag.ExitOnError)
	url := fs.String("url", "http://127.0.0.1:3100", "Loki base URL")
	days := fs.Int("days", 30, "days of history")
	endFlag := fs.String("end", "", "end of the history (RFC3339, default now)")
	seed := fs.Uint64("seed", 20261210, "random seed")
	batch := fs.Int("batch", 4000, "lines per push")
	fs.Parse(args)

	end := time.Now().UTC().Truncate(time.Second)
	if *endFlag != "" {
		var err error
		if end, err = time.Parse(time.RFC3339, *endFlag); err != nil {
			fatal(err)
		}
	}
	start := end.Add(-time.Duration(*days) * 24 * time.Hour)

	var wg sync.WaitGroup
	var mu sync.Mutex
	total := 0
	errs := make(chan error, len(shoplog.Services))
	for i, service := range shoplog.Services {
		wg.Add(1)
		go func(i int, service string) {
			defer wg.Done()
			r := rand.New(rand.NewPCG(*seed, uint64(i)))
			byPod := map[string]*stream{}
			n := 0
			flush := func() error {
				var streams []stream
				for _, s := range byPod {
					streams = append(streams, *s)
				}
				clear(byPod)
				n = 0
				return pushRetry(*url, streams)
			}
			for t := start; t.Before(end); t = t.Add(shoplog.Gap(r, service)) {
				pod := podName(*seed, service, t)
				s := byPod[pod]
				if s == nil {
					s = &stream{Stream: labels(service, pod)}
					byPod[pod] = s
				}
				s.Values = append(s.Values, [2]string{strconv.FormatInt(t.UnixNano(), 10), shoplog.Line(r, service, t)})
				n++
				if n >= *batch {
					if err := flush(); err != nil {
						errs <- err
						return
					}
					mu.Lock()
					total += *batch
					if total%(*batch*250) == 0 {
						fmt.Printf("pushed %d lines, %s at %s\n", total, service, t.Format(time.DateOnly))
					}
					mu.Unlock()
				}
			}
			if n > 0 {
				if err := flush(); err != nil {
					errs <- err
				}
			}
		}(i, service)
	}
	wg.Wait()
	close(errs)
	for err := range errs {
		fatal(err)
	}
	fmt.Printf("pushed %d days of history, %s to %s\n", *days, start.Format(time.RFC3339), end.Format(time.RFC3339))
}

func burst(args []string) {
	fs := flag.NewFlagSet("burst", flag.ExitOnError)
	url := fs.String("url", "", "Loki base URL")
	pod := fs.String("pod", "", "pod name for the stream labels")
	service := fs.String("service", "payments", "service whose logs to push")
	maxDur := fs.Duration("max", 2*time.Minute, "give up after this long")
	fs.Parse(args)
	if *url == "" || *pod == "" {
		fatal(fmt.Errorf("burst needs -url and -pod"))
	}
	stop := make(chan os.Signal, 1)
	signal.Notify(stop, syscall.SIGTERM, syscall.SIGINT)
	deadline := time.Now().Add(*maxDur)
	r := rand.New(rand.NewPCG(uint64(time.Now().UnixNano()), 7))
	failures, sent := 0, 0
	for time.Now().Before(deadline) {
		select {
		case <-stop:
			fmt.Printf("stopped after %d lines\n", sent)
			return
		default:
		}
		s := stream{Stream: labels(*service, *pod)}
		t := time.Now()
		for i := 0; i < 2000; i++ {
			t = t.Add(time.Microsecond)
			s.Values = append(s.Values, [2]string{strconv.FormatInt(t.UnixNano(), 10), shoplog.Line(r, *service, t)})
		}
		if err := push(*url, []stream{s}); err != nil {
			failures++
			if failures == 1 || failures%10 == 0 {
				fmt.Println(err)
			}
			if failures >= 30 {
				fmt.Printf("giving up after %d failed pushes, %d lines sent\n", failures, sent)
				return
			}
			time.Sleep(500 * time.Millisecond)
			continue
		}
		failures = 0
		sent += len(s.Values)
	}
	fmt.Printf("time is up after %d lines\n", sent)
}

func canary(args []string) {
	fs := flag.NewFlagSet("canary", flag.ExitOnError)
	url := fs.String("url", "", "Loki base URL")
	pod := fs.String("pod", "", "pod name for the stream labels")
	service := fs.String("service", "checkout", "service the line belongs to")
	token := fs.String("token", "", "token to carry")
	fs.Parse(args)
	if *url == "" || *pod == "" || *token == "" {
		fatal(fmt.Errorf("canary needs -url, -pod and -token"))
	}
	t := time.Now()
	line, _ := json.Marshal(map[string]any{
		"ts": t.UTC().Format(time.RFC3339Nano), "level": "info", "service": *service,
		"msg": "audit checkpoint", "checkpoint": *token,
	})
	s := stream{Stream: labels(*service, *pod), Values: [][2]string{{strconv.FormatInt(t.UnixNano(), 10), string(line)}}}
	if err := push(*url, []stream{s}); err != nil {
		fatal(err)
	}
	fmt.Println(t.UnixNano())
}

func fatal(err error) {
	fmt.Fprintln(os.Stderr, "history-gen:", err)
	os.Exit(1)
}

func main() {
	if len(os.Args) < 2 {
		fmt.Fprintln(os.Stderr, "usage: history-gen history|burst|canary [flags]")
		os.Exit(2)
	}
	switch os.Args[1] {
	case "history":
		history(os.Args[2:])
	case "burst":
		burst(os.Args[2:])
	case "canary":
		canary(os.Args[2:])
	default:
		fmt.Fprintf(os.Stderr, "unknown command %q\n", os.Args[1])
		os.Exit(2)
	}
}
