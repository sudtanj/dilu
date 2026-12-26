package main

import (
	"context"
	"errors"
	"io"
	"net/http"
	"time"
)

const (
	retryBudget = 60 * time.Second
	retryPause  = 5 * time.Second
)

type endpoints struct {
	tokenURL    string
	osLoginBase string
	computeBase string
	iapURL      string
}

func prodEndpoints() endpoints {
	return endpoints{
		tokenURL:    "https://oauth2.googleapis.com/token",
		osLoginBase: "https://oslogin.googleapis.com/v1",
		computeBase: "https://compute.googleapis.com/compute/v1",
		iapURL:      "wss://tunnel.cloudproxy.app/v4/connect",
	}
}

// app holds everything a run touches. Tests build one with fake endpoints and an injected clock.
type app struct {
	ep        endpoints
	cfg       config
	api       *http.Client
	ws        *http.Client
	now       func() time.Time
	sleep     func(context.Context, time.Duration) error
	newTicker func(time.Duration) (<-chan time.Time, func())
	stdin     io.Reader
	stdout    io.Writer
	stderr    io.Writer
	dialIAP   func(context.Context, *app, tokenFunc) (*tunnelConn, error)

	// budgetEnd is when pre-start retries stop; execute sets it once so all stages share one budget.
	budgetEnd time.Time
	// abort cancels the run with a cause; execute sets it. sessionSetup overrides the 15 s session bound.
	abort        context.CancelCauseFunc
	sessionSetup time.Duration
}

// retry runs fn again after a transient *toolErr until the shared budget is spent or ctx ends.
func retry(ctx context.Context, a *app, fn func(context.Context) error) error {
	end := a.budgetEnd
	if end.IsZero() {
		end = a.now().Add(retryBudget)
	}
	for {
		err := fn(ctx)
		var te *toolErr
		if !errors.As(err, &te) || !te.transient || a.now().Add(retryPause).After(end) {
			return err
		}
		if a.sleep(ctx, retryPause) != nil {
			return err
		}
	}
}

const defaultSetupTimeout = 15 * time.Second

// setupTimeout bounds opening the session and the exec request.
func (a *app) setupTimeout() time.Duration {
	if a.sessionSetup > 0 {
		return a.sessionSetup
	}
	return defaultSetupTimeout
}

var errPanic = errors.New("panic in a goroutine")

// catch is called as `defer func() { a.catch(recover()) }()` in every goroutine. It reports whether r
// was a panic, in which case the whole run is cancelled and execute answers 207. Nothing is printed here.
func (a *app) catch(r any) bool {
	if r == nil {
		return false
	}
	if a.abort != nil {
		a.abort(errPanic)
	}
	return true
}
