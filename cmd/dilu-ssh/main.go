// Command dilu-ssh runs one command over SSH with a password on a host whose key is pinned, or on a
// Tailscale address reached through tailscale0.
package main

import (
	"context"
	"net"
	"os"
	"os/signal"
	"syscall"
	"time"
)

func main() {
	os.Exit(run())
}

func run() (code int) {
	// A closed stdout or stderr must fail the write, not kill the process before it reports.
	signal.Ignore(syscall.SIGPIPE)
	out := newToolOut(os.Stderr)
	defer func() {
		if recover() != nil {
			out.printf("error[internal]: unexpected failure")
			code = exitInternal
		}
	}()
	if err := harden(); err != nil {
		return report(context.Background(), out, newErr(classInternal, "process hardening failed"))
	}
	cfg, err := loadConfig(os.Getenv, os.Args[1:])
	if err != nil {
		return report(context.Background(), out, err)
	}

	ctx, cancel := context.WithCancelCause(context.Background())
	defer cancel(nil)
	signals := make(chan os.Signal, 2)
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
		// A second signal does not wait for the run to wind down, which a blocked output write can stall.
		if s, ok := (<-signals).(syscall.Signal); ok {
			os.Exit(128 + int(s))
		}
	}()

	// Without a pin, bind to tailscale0 too: if the peer route vanishes mid-connection the kernel
	// cannot fall back to the default route with the password still to come.
	d := &net.Dialer{}
	if cfg.hostKey == nil {
		d.Control = func(_, _ string, c syscall.RawConn) error {
			var serr error
			if err := c.Control(func(fd uintptr) {
				serr = syscall.SetsockoptString(int(fd), syscall.SOL_SOCKET, syscall.SO_BINDTODEVICE, "tailscale0")
			}); err != nil {
				return err
			}
			return serr
		}
	}
	return execute(ctx, &app{
		cfg:       cfg,
		dialer:    d,
		stdin:     os.Stdin,
		stdout:    os.Stdout,
		stderr:    os.Stderr,
		sleep:     sleepContext,
		newTicker: newTicker,
	})
}

// harden keeps the password out of core dumps and away from same-user reads of this process.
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
