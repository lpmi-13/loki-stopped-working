// Package shoplog generates the JSON log lines of the three "shop" services.
//
// The live services (cmd/shop) and the history baked into the image
// (cmd/history-gen) use the same generator and the same rate, so a day of
// history takes as much disk as a day of live logs.
package shoplog

import (
	"encoding/hex"
	"encoding/json"
	"fmt"
	"math/rand/v2"
	"time"
)

// Services are the shop's services, each a single-replica Deployment.
var Services = []string{"checkout", "cart", "payments"}

// LinesPerSecond is the average log rate of each service. The rate is
// calibrated so that 30 days of logs fill about 90% of a 512Mi volume, about
// 15 MB a day (see docs/spike-results.md, S7).
var LinesPerSecond = map[string]float64{
	"checkout": 0.5,
	"cart":     0.65,
	"payments": 0.4,
}

var (
	skus      = []string{"tea-earl-grey", "mug-blue", "kettle-steel", "tea-sencha", "filter-paper", "tin-small", "tray-oak", "honey-jar", "spoon-set", "teapot-glass"}
	providers = []string{"stripe", "adyen", "paypal"}
	currency  = []string{"EUR", "EUR", "EUR", "GBP", "USD"}
	regions   = []string{"eu-west", "eu-west", "eu-central", "us-east"}
	reasons   = []string{"insufficient_funds", "card_expired", "do_not_honor", "suspected_fraud"}
)

func id(r *rand.Rand, n int) string {
	b := make([]byte, n)
	for i := range b {
		b[i] = byte(r.Uint32())
	}
	return hex.EncodeToString(b)
}

// Line returns one JSON log line of service at time t.
func Line(r *rand.Rand, service string, t time.Time) string {
	ev := map[string]any{
		"ts":         t.UTC().Format(time.RFC3339Nano),
		"service":    service,
		"trace_id":   id(r, 16),
		"request_id": id(r, 8),
	}
	p := r.Float64()
	switch service {
	case "checkout":
		order := fmt.Sprintf("ord_%s", id(r, 6))
		switch {
		case p < 0.55:
			ev["level"], ev["msg"] = "info", "order placed"
			ev["order_id"], ev["user_id"] = order, fmt.Sprintf("usr_%06d", r.IntN(250000))
			ev["items"], ev["total_cents"] = 1+r.IntN(6), 300+r.IntN(25000)
			ev["region"], ev["duration_ms"] = regions[r.IntN(len(regions))], 20+r.IntN(400)
		case p < 0.9:
			ev["level"], ev["msg"] = "info", "inventory reserved"
			ev["order_id"], ev["sku"], ev["qty"] = order, skus[r.IntN(len(skus))], 1+r.IntN(4)
			ev["warehouse"] = fmt.Sprintf("wh-%d", 1+r.IntN(3))
		case p < 0.98:
			ev["level"], ev["msg"] = "warn", "order retry"
			ev["order_id"], ev["attempt"], ev["reason"] = order, 2+r.IntN(2), "payment_pending"
		default:
			ev["level"], ev["msg"] = "error", "order failed"
			ev["order_id"], ev["reason"] = order, reasons[r.IntN(len(reasons))]
		}
	case "cart":
		cart := fmt.Sprintf("cart_%s", id(r, 6))
		switch {
		case p < 0.45:
			ev["level"], ev["msg"] = "info", "item added"
			ev["cart_id"], ev["sku"], ev["qty"] = cart, skus[r.IntN(len(skus))], 1+r.IntN(3)
		case p < 0.8:
			ev["level"], ev["msg"] = "info", "cart viewed"
			ev["cart_id"], ev["items"], ev["duration_ms"] = cart, r.IntN(9), 2+r.IntN(60)
		case p < 0.97:
			ev["level"], ev["msg"] = "info", "item removed"
			ev["cart_id"], ev["sku"] = cart, skus[r.IntN(len(skus))]
		default:
			ev["level"], ev["msg"] = "warn", "cart expired"
			ev["cart_id"], ev["idle_minutes"] = cart, 60+r.IntN(600)
		}
	default: // payments
		pay := fmt.Sprintf("pay_%s", id(r, 6))
		switch {
		case p < 0.8:
			ev["level"], ev["msg"] = "info", "charge created"
			ev["payment_id"], ev["amount_cents"] = pay, 300+r.IntN(25000)
			ev["currency"], ev["provider"] = currency[r.IntN(len(currency))], providers[r.IntN(len(providers))]
			ev["latency_ms"] = 80 + r.IntN(900)
		case p < 0.95:
			ev["level"], ev["msg"] = "warn", "charge declined"
			ev["payment_id"], ev["reason"] = pay, reasons[r.IntN(len(reasons))]
			ev["provider"] = providers[r.IntN(len(providers))]
		default:
			ev["level"], ev["msg"] = "error", "provider timeout"
			ev["payment_id"], ev["provider"] = pay, providers[r.IntN(len(providers))]
			ev["timeout_ms"], ev["will_retry"] = 3000, r.IntN(4) != 0
		}
	}
	b, _ := json.Marshal(ev)
	return string(b)
}

// Gap returns the time to the next line of a service, so lines arrive at
// LinesPerSecond on average.
func Gap(r *rand.Rand, service string) time.Duration {
	mean := float64(time.Second) / LinesPerSecond[service]
	return time.Duration(r.ExpFloat64() * mean)
}
