// Command dilu-gcp-ssh runs one command on a GCP VM over an IAP SSH tunnel, with a service account key.
package main

import (
	"context"
	"os"
	"os/signal"
	"syscall"
	"time"
)

func main() {
	os.Exit(run())
}

func run() (code int) {
	out := newToolOut(os.Stderr)
	defer func() {
		if recover() != nil {
			out.printf("error[internal]: unexpected failure")
			code = exitInternal
		}
	}()
	if err := harden(); err != nil {
		return report(context.Background(), out, newErr(classInternal, false, "process hardening failed"))
	}
	cfg, err := loadConfig(os.Getenv, os.Args[1:])
	if err != nil {
		return report(context.Background(), out, err)
	}
	api, ws, err := newHTTPClients(caBundle)
	if err != nil {
		return report(context.Background(), out, err)
	}

	ctx, cancel := context.WithCancelCause(context.Background())
	defer cancel(nil)
	signals := make(chan os.Signal, 1)
	signal.Notify(signals, syscall.SIGINT, syscall.SIGTERM)
	go func() {
		defer func() {
			if recover() != nil {
				cancel(errPanic)
			}
		}()
		if s, ok := (<-signals).(syscall.Signal); ok {
			cancel(signalCause(s))
		}
	}()

	return execute(ctx, &app{
		ep:        prodEndpoints(),
		cfg:       cfg,
		api:       api,
		ws:        ws,
		now:       time.Now,
		sleep:     sleepContext,
		newTicker: newTicker,
		stdin:     os.Stdin,
		stdout:    os.Stdout,
		stderr:    os.Stderr,
		dialIAP:   dialIAP,
	})
}

// harden keeps the key out of core dumps and away from same-user reads of this process.
func harden() error {
	if err := syscall.Setrlimit(syscall.RLIMIT_CORE, &syscall.Rlimit{}); err != nil {
		return err
	}
	const prSetDumpable = 4
	if _, _, errno := syscall.RawSyscall(syscall.SYS_PRCTL, prSetDumpable, 0, 0); errno != 0 {
		return errno
	}
	return nil
}

func sleepContext(ctx context.Context, d time.Duration) error {
	t := time.NewTimer(d)
	defer t.Stop()
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-t.C:
		return nil
	}
}

func newTicker(d time.Duration) (<-chan time.Time, func()) {
	t := time.NewTicker(d)
	return t.C, t.Stop
}
