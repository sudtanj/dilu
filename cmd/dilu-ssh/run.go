package main

import (
	"context"
	"errors"
	"io"
	"time"
)

// app holds everything a run touches. Tests build one with a fake dialer, sleep and ticker.
type app struct {
	cfg       config
	dialer    dialer
	stdin     io.Reader
	stdout    io.Writer
	stderr    io.Writer
	sleep     func(context.Context, time.Duration) error
	newTicker func(time.Duration) (<-chan time.Time, func())

	// Zero means the default.
	connectTimeout   time.Duration
	connectBudget    time.Duration
	retryPause       time.Duration
	handshakeTimeout time.Duration
	sessionSetup     time.Duration

	// abort cancels the run with a cause; execute sets it.
	abort context.CancelCauseFunc
}

// execute runs the whole flow and returns the exit code. It never panics: a panic prints a fixed line,
// never the panic value, and exits 207.
func execute(ctx context.Context, a *app) (code int) {
	out := newToolOut(a.stderr)
	defer func() {
		if recover() != nil {
			out.printf("error[internal]: unexpected failure")
			code = exitInternal
		}
	}()
	ctx, abort := context.WithCancelCause(ctx)
	defer abort(nil)
	a.abort = abort

	conn, err := connect(ctx, a)
	if err != nil {
		return failEarly(ctx, out, err)
	}
	client, err := handshake(ctx, a, conn)
	if err != nil {
		return failEarly(ctx, out, err)
	}
	defer client.Close()

	status, started, err := runCommand(ctx, a, client, conn, out)
	switch {
	case err != nil && !started:
		return failEarly(ctx, out, err)
	case err != nil || panicked(ctx):
		return report(ctx, out, err)
	}
	return status
}

var errPanic = errors.New("panic in a goroutine")

func panicked(ctx context.Context) bool { return context.Cause(ctx) == errPanic }

// catch is called as `defer func() { a.catch(recover()) }()` in every goroutine. A panic cancels the
// whole run and execute answers 207. Nothing is printed here.
func (a *app) catch(r any) {
	if r != nil && a.abort != nil {
		a.abort(errPanic)
	}
}

// failEarly reports an error from before the command started. An interrupt that arrived by then exits
// 128+N; after the start it is exit 206 like any other lost run.
func failEarly(ctx context.Context, out *toolOut, err error) int {
	if sig, ok := context.Cause(ctx).(signalCause); ok {
		out.printf("interrupted")
		return 128 + int(sig)
	}
	return report(ctx, out, err)
}

// report prints the one error line for err and returns its exit code. A panic in any goroutine wins.
func report(ctx context.Context, out *toolOut, err error) int {
	var te *toolErr
	if panicked(ctx) || !errors.As(err, &te) {
		te = newErr(classInternal, "unexpected failure")
	}
	out.printf("error[%s]: %s", te.class, te.msg)
	return te.class.exit()
}
