// Command fakestripe stands in for Stripe, so the demo also runs without a Stripe
// account. It knows only the calls this service makes, approves every card, keeps
// everything in memory and sends no webhooks. It proves nothing about Stripe itself.
package main

import (
	"crypto/rand"
	"encoding/json"
	"log"
	"net/http"
	"strconv"
	"sync"
	"time"
)

type intent struct {
	status                     string
	amount, captured, refunded int64
	captureBefore              int64
}

type server struct {
	mu      sync.Mutex
	intents map[string]*intent
	saved   map[string][]byte // first answer per idempotency key, as at Stripe
}

type object = map[string]any

func newServer() http.Handler {
	s := &server{intents: map[string]*intent{}, saved: map[string][]byte{}}
	mux := http.NewServeMux()
	mux.HandleFunc("GET /healthz", func(http.ResponseWriter, *http.Request) {})
	mux.HandleFunc("POST /v1/payment_intents", s.handle(func(r *http.Request) (object, string) {
		id := "pi_fake_" + rand.Text()
		s.intents[id] = &intent{status: "requires_payment_method", amount: cents(r, "amount")}
		return s.view(id), ""
	}))
	mux.HandleFunc("GET /v1/payment_intents/{id}", s.handle(func(r *http.Request) (object, string) {
		return s.view(r.PathValue("id")), ""
	}))
	mux.HandleFunc("POST /v1/payment_intents/{id}/confirm", s.change("requires_payment_method", func(r *http.Request, pi *intent) bool {
		pi.status, pi.captureBefore = "requires_capture", time.Now().Add(7*24*time.Hour).Unix()
		return true
	}))
	mux.HandleFunc("POST /v1/payment_intents/{id}/capture", s.change("requires_capture", func(r *http.Request, pi *intent) bool {
		amount := cents(r, "amount_to_capture")
		if amount <= 0 || amount > pi.amount {
			return false
		}
		pi.status, pi.captured = "succeeded", amount
		return true
	}))
	mux.HandleFunc("POST /v1/payment_intents/{id}/cancel", s.handle(func(r *http.Request) (object, string) {
		pi := s.intents[r.PathValue("id")]
		if pi != nil && (pi.status == "succeeded" || pi.status == "canceled") {
			return nil, "payment_intent_unexpected_state"
		}
		if pi != nil {
			pi.status = "canceled"
		}
		return s.view(r.PathValue("id")), ""
	}))
	mux.HandleFunc("POST /v1/refunds", s.handle(func(r *http.Request) (object, string) {
		pi, amount := s.intents[r.FormValue("payment_intent")], cents(r, "amount")
		if pi == nil {
			return nil, "resource_missing"
		}
		if amount <= 0 || amount > pi.captured-pi.refunded {
			return nil, "charge_already_refunded"
		}
		pi.refunded += amount
		return object{"id": "re_fake_" + rand.Text(), "object": "refund", "amount": amount, "status": "succeeded"}, ""
	}))
	return mux
}

// change allows a step only from one status.
func (s *server) change(from string, step func(*http.Request, *intent) bool) http.HandlerFunc {
	return s.handle(func(r *http.Request) (object, string) {
		id := r.PathValue("id")
		if pi := s.intents[id]; pi != nil {
			if pi.status != from {
				return nil, "payment_intent_unexpected_state"
			}
			if !step(r, pi) {
				return nil, "amount_too_large"
			}
		}
		return s.view(id), ""
	})
}

func (s *server) view(id string) object {
	pi := s.intents[id]
	if pi == nil {
		return nil
	}
	v := object{"id": id, "object": "payment_intent", "status": pi.status, "amount": pi.amount,
		"amount_received": pi.captured, "amount_capturable": 0, "client_secret": id + "_secret_fake"}
	if pi.status == "requires_capture" {
		v["amount_capturable"] = pi.amount
	}
	if pi.captureBefore != 0 {
		v["latest_charge"] = object{"id": "ch_" + id, "object": "charge", "payment_method_details": object{
			"type": "card", "card": object{"capture_before": pi.captureBefore}}}
	}
	return v
}

// handle runs one request at a time and repeats the first answer for a known key.
func (s *server) handle(answer func(*http.Request) (object, string)) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		s.mu.Lock()
		defer s.mu.Unlock()
		w.Header().Set("Content-Type", "application/json")
		key := r.Header.Get("Idempotency-Key")
		if body, ok := s.saved[key]; ok && key != "" {
			w.Write(body)
			return
		}
		result, code := answer(r)
		if result == nil {
			if code == "" {
				code = "resource_missing"
			}
			w.WriteHeader(http.StatusBadRequest)
			json.NewEncoder(w).Encode(object{"error": object{"type": "invalid_request_error", "code": code, "message": code}})
			return
		}
		body, _ := json.Marshal(result)
		if key != "" {
			s.saved[key] = body
		}
		w.Write(body)
	}
}

func cents(r *http.Request, field string) int64 {
	n, _ := strconv.ParseInt(r.FormValue(field), 10, 64)
	return n
}

func main() {
	log.Println("stand-in for Stripe on port 12111; no real payments")
	log.Fatal(http.ListenAndServe(":12111", newServer()))
}
