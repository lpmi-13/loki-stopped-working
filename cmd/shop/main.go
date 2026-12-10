// Command shop is one of the shop's services. It does no real work: it writes
// the service's JSON logs to stdout at a low, steady rate.
//
//	shop <service>
package main

import (
	"fmt"
	"math/rand/v2"
	"os"
	"os/signal"
	"syscall"
	"time"

	"lokilab/internal/shoplog"
)

func main() {
	if len(os.Args) != 2 {
		fmt.Fprintln(os.Stderr, "usage: shop <checkout|cart|payments>")
		os.Exit(2)
	}
	service := os.Args[1]
	if _, ok := shoplog.LinesPerSecond[service]; !ok {
		fmt.Fprintf(os.Stderr, "unknown service %q\n", service)
		os.Exit(2)
	}
	stop := make(chan os.Signal, 1)
	signal.Notify(stop, syscall.SIGTERM, syscall.SIGINT)

	r := rand.New(rand.NewPCG(uint64(time.Now().UnixNano()), uint64(os.Getpid())))
	fmt.Println(shoplog.Line(r, service, time.Now()))
	for {
		select {
		case <-stop:
			return
		case <-time.After(shoplog.Gap(r, service)):
			fmt.Println(shoplog.Line(r, service, time.Now()))
		}
	}
}
