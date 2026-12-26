package main

import (
	"context"
	"errors"
	"testing"
	"time"
)

func clockApp() (*app, *fakeClock) {
	clk := newFakeClock()
	return &app{now: clk.Now, sleep: clk.Sleep}, clk
}

func transientErr() error {
	return &toolErr{class: classTunnel, msg: "relay dial: network error", transient: true}
}

func sum(ds []time.Duration) (t time.Duration) {
	for _, d := range ds {
		t += d
	}
	return t
}

func TestRetryTransientThenOK(t *testing.T) {
	a, clk := clockApp()
	calls := 0
	err := retry(context.Background(), a, func(context.Context) error {
		calls++
		if calls <= 2 {
			return transientErr()
		}
		return nil
	})
	if err != nil || calls != 3 {
		t.Fatalf("err %v after %d calls, want nil after 3", err, calls)
	}
	if got := clk.slept(); len(got) != 2 || got[0] != 5*time.Second || got[1] != 5*time.Second {
		t.Errorf("sleeps %v, want two of 5s", got)
	}
}

func TestRetryPermanentIsNotRetried(t *testing.T) {
	a, clk := clockApp()
	calls := 0
	want := &toolErr{class: classAuth, msg: "HTTP 403"}
	err := retry(context.Background(), a, func(context.Context) error {
		calls++
		return want
	})
	var te *toolErr
	if !errors.As(err, &te) || te.class != classAuth || calls != 1 || len(clk.slept()) != 0 {
		t.Fatalf("err %v, calls %d, sleeps %v", err, calls, clk.slept())
	}
}

func TestRetryBudgetIsSixtySeconds(t *testing.T) {
	a, clk := clockApp()
	calls := 0
	err := retry(context.Background(), a, func(context.Context) error {
		calls++
		return transientErr()
	})
	var te *toolErr
	if !errors.As(err, &te) || te.class != classTunnel {
		t.Fatalf("want the last transient error back, got %v", err)
	}
	if total := sum(clk.slept()); total > 60*time.Second || total < 45*time.Second {
		t.Errorf("slept %v in total, want close to but not over 60s", total)
	}
	if calls < 10 || calls > 13 {
		t.Errorf("%d attempts in a 60s budget with 5s sleeps", calls)
	}
}

// A first attempt that burns its full 15 s dial and 15 s handshake still leaves a second attempt.
func TestSecondAttemptFits(t *testing.T) {
	a, clk := clockApp()
	calls := 0
	err := retry(context.Background(), a, func(context.Context) error {
		calls++
		clk.Advance(30 * time.Second)
		if calls == 1 {
			return transientErr()
		}
		return nil
	})
	if err != nil || calls != 2 {
		t.Fatalf("err %v after %d calls, want nil after 2", err, calls)
	}
}

func TestRetryStopsOnCancel(t *testing.T) {
	a, _ := clockApp()
	ctx, cancel := context.WithCancel(context.Background())
	calls := 0
	err := retry(ctx, a, func(context.Context) error {
		calls++
		cancel()
		return transientErr()
	})
	if err == nil || calls != 1 {
		t.Fatalf("err %v after %d calls, want an error after 1", err, calls)
	}
}

func TestRetryNeverRunsAfterBudget(t *testing.T) {
	a, clk := clockApp()
	calls := 0
	_ = retry(context.Background(), a, func(context.Context) error {
		calls++
		clk.Advance(61 * time.Second)
		return transientErr()
	})
	if calls != 1 {
		t.Errorf("%d attempts after the budget was gone, want 1", calls)
	}
}
