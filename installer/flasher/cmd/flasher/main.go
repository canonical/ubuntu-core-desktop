// Command flasher is the minimal Ubuntu Core Desktop installer. It runs
// as PID 1 in a busybox initramfs (no systemd, no udev, no Python): find
// the installation medium, let the user pick a target disk, verify the
// compressed image, wipe the old layout and write the bmap ranges.
package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/signal"
	"strings"

	"golang.org/x/sys/unix"
)

const versionString = "flasher 0.1.0 (Ubuntu Core Desktop minimal installer)"

// errHelp is returned by parseFlags for -h/--help.
var errHelp = errors.New("help requested")

type options struct {
	list    bool
	write   bool
	sha256  string
	reboot  bool
	version bool
	args    []string
}

func main() {
	os.Exit(run(os.Args[1:]))
}

func run(args []string) int {
	opts, err := parseFlags(args)
	if err != nil {
		if errors.Is(err, errHelp) {
			usage(os.Stdout)
			return 0
		}
		fmt.Fprintf(os.Stderr, "flasher: %v\n\n", err)
		usage(os.Stderr)
		return 2
	}

	switch {
	case opts.version:
		if len(opts.args) != 0 {
			fmt.Fprintln(os.Stderr, "flasher: --version takes no arguments")
			return 2
		}
		fmt.Println(versionString)
		return 0

	case opts.list:
		if len(opts.args) != 0 {
			fmt.Fprintln(os.Stderr, "flasher: --list takes no arguments")
			return 2
		}
		if err := runList("/sys", "/dev", os.Stdout); err != nil {
			fmt.Fprintf(os.Stderr, "flasher: %v\n", err)
			return 1
		}
		return 0

	case opts.write:
		if len(opts.args) != 3 {
			fmt.Fprintln(os.Stderr, "flasher: --write needs exactly IMAGE BMAP DEV")
			usage(os.Stderr)
			return 2
		}
		ctx, stop := signal.NotifyContext(context.Background(), unix.SIGINT, unix.SIGTERM)
		defer stop()
		err := runWrite(ctx, writeConfig{
			imagePath:   opts.args[0],
			bmapPath:    opts.args[1],
			devPath:     opts.args[2],
			expectedSHA: opts.sha256,
			out:         os.Stdout,
		})
		if err != nil {
			if errors.Is(err, context.Canceled) {
				fmt.Fprintln(os.Stderr, "flasher: interrupted; the target is incomplete")
			} else {
				fmt.Fprintf(os.Stderr, "flasher: %v\n", err)
			}
			return 1
		}
		return 0

	case len(opts.args) != 0:
		fmt.Fprintln(os.Stderr, "flasher: unexpected arguments (use --write IMAGE BMAP DEV or --list)")
		usage(os.Stderr)
		return 2

	case opts.sha256 != "":
		fmt.Fprintln(os.Stderr, "flasher: --sha256 is only used with --write")
		return 2

	default:
		return runInteractive(interactiveOptions{reboot: opts.reboot})
	}
}

// parseFlags parses flags that may appear before or after the positional
// arguments, so "--write IMAGE BMAP DEV --sha256 HEX" works as written in
// the documentation (the standard flag package stops at the first
// positional argument).
func parseFlags(args []string) (*options, error) {
	opts := &options{}
	for i := 0; i < len(args); i++ {
		a := args[i]
		switch {
		case a == "--":
			opts.args = append(opts.args, args[i+1:]...)
			return opts, nil
		case a == "-h" || a == "--help":
			return nil, errHelp
		case a == "-list" || a == "--list":
			opts.list = true
		case a == "-write" || a == "--write":
			opts.write = true
		case a == "-reboot" || a == "--reboot":
			opts.reboot = true
		case a == "-version" || a == "--version":
			opts.version = true
		case a == "-sha256" || a == "--sha256":
			if i+1 >= len(args) {
				return nil, fmt.Errorf("%s needs a value", a)
			}
			i++
			opts.sha256 = args[i]
		case strings.HasPrefix(a, "--sha256="):
			opts.sha256 = strings.TrimPrefix(a, "--sha256=")
		case strings.HasPrefix(a, "-sha256="):
			opts.sha256 = strings.TrimPrefix(a, "-sha256=")
		case strings.HasPrefix(a, "-") && a != "-":
			return nil, fmt.Errorf("unknown flag %q", a)
		default:
			opts.args = append(opts.args, a)
		}
	}
	return opts, nil
}

func usage(w io.Writer) {
	fmt.Fprint(w, `Usage:
  flasher                       interactive installer (needs a terminal)
  flasher --list                list block devices and exit
  flasher --write IMAGE BMAP DEV [--sha256 HEX]
                                write a zstd image using its bmap, no TTY;
                                without --sha256, IMAGE's SHA256SUMS is used
  flasher --version             print the version and exit

The interactive installer finds the medium under /run/medium, excludes the
boot medium from the target list and asks for the exact device name before
erasing anything.
`)
}
