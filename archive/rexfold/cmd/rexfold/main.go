package main

import (
	"bufio"
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/signal"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/EYH0602/rexfold/internal/config"
	"github.com/EYH0602/rexfold/internal/launchagent"
	"github.com/EYH0602/rexfold/internal/relay"
	"github.com/EYH0602/rexfold/internal/rex"
)

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	if err := run(ctx, os.Args[1:], os.Stdin, os.Stdout, os.Stderr); err != nil {
		fmt.Fprintln(os.Stderr, "rexfold:", err)
		os.Exit(1)
	}
}

var version = "development"

const usage = `Usage: rexfold [--config-dir ABSOLUTE_PATH] COMMAND

  init [--port PORT] [--host-id UUID]   Create an empty private configuration
  project add                          Add a project and choose its first Rex source
  source add                           Add another source to a project
  project list                         List projects and their saved source sessions
  project rename --project P --name N  Change a project's name without changing its ID
  project move --project P [--before B] Change project order (omit --before to move last)
  doctor                               Check each configured upstream without changing it
  migrate capture --address URL --session-id ID  Read the old relay's identity and layout
  migrate import --manifest FILE       Import a private backup into a new config directory
  migrate verify --manifest FILE       Compare the running relay with the saved layout
  start                                Start the Projects Host now and at login
  stop                                 Remove this LaunchAgent; leave upstreams running
  serve                                Run the same local service in the foreground
  version                              Print the RexFold build version

The Projects Host supports same-user native Rex clients on macOS only.
`

func run(ctx context.Context, args []string, input io.Reader, out, stderr io.Writer) error {
	root := flags("rexfold", stderr)
	dir := root.String("config-dir", "", "absolute configuration directory")
	root.Usage = func() { fmt.Fprint(out, usage) }
	if err := root.Parse(args); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			return nil
		}
		return err
	}
	args = root.Args()
	if len(args) == 0 || args[0] == "help" {
		fmt.Fprint(out, usage)
		return nil
	}
	if args[0] == "version" {
		if len(args) != 1 {
			return errors.New("version does not take arguments")
		}
		fmt.Fprintln(out, version)
		return nil
	}
	if args[0] == "migrate" {
		return migrate(ctx, *dir, args[1:], out, stderr)
	}
	if *dir == "" {
		var err error
		*dir, err = config.DefaultDir()
		if err != nil {
			return err
		}
	}
	cmd := args[0]
	if cmd != "init" && cmd != "project" && cmd != "source" && cmd != "doctor" && cmd != "start" && cmd != "stop" && cmd != "serve" {
		return fmt.Errorf("unknown command %q", cmd)
	}
	if cmd == "init" {
		sub := flags("init", stderr)
		port := sub.Int("port", 0, "preserve this fixed port when migrating")
		host := sub.String("host-id", "", "preserve this host UUID when migrating")
		if err := parse(sub, args[1:]); err != nil {
			if errors.Is(err, flag.ErrHelp) {
				return nil
			}
			return err
		}
		store, err := config.Open(*dir, true)
		if err != nil {
			return err
		}
		cfg, err := store.Init(*host, *port)
		if err != nil {
			return err
		}
		fmt.Fprintf(out, "Projects Host: http://%s\nHost ID: %s\nConfiguration: %s\n", cfg.Address(), cfg.HostID, filepath.Join(store.Dir, "config.json"))
		return nil
	}
	store, err := config.Open(*dir, false)
	if err != nil {
		return err
	}
	switch cmd {
	case "project", "source":
		err = configure(ctx, store, cmd, args[1:], bufio.NewReader(input), out, stderr)
		if errors.Is(err, flag.ErrHelp) {
			return nil
		}
		return err
	default:
		if len(args) != 1 {
			return fmt.Errorf("%s does not take arguments", cmd)
		}
	}
	if cmd == "serve" {
		return relay.Run(ctx, store)
	}
	if cmd == "stop" {
		if err := launchagent.Stop(ctx, store); err != nil {
			return err
		}
		fmt.Fprintln(out, "RexFold is stopped. Upstream Rex servers were not changed.")
		return nil
	}
	cfg, err := store.Load()
	if err != nil {
		return err
	}
	switch cmd {
	case "doctor":
		return doctor(ctx, cfg, out)
	case "start":
		bin, err := os.Executable()
		if err != nil {
			return err
		}
		bin, err = filepath.EvalSymlinks(bin)
		if err != nil {
			return err
		}
		if err := launchagent.Start(ctx, store, cfg, bin); err != nil {
			return err
		}
		path, err := launchagent.Path(store)
		if err != nil {
			return err
		}
		fmt.Fprintf(out, "Projects Host: http://%s\nLaunchAgent: %s\n", cfg.Address(), path)
	}
	return nil
}

func flags(name string, stderr io.Writer) *flag.FlagSet {
	f := flag.NewFlagSet(name, flag.ContinueOnError)
	f.SetOutput(stderr)
	return f
}
func parse(f *flag.FlagSet, args []string) error {
	if err := f.Parse(args); err != nil {
		return err
	}
	if f.NArg() != 0 {
		return fmt.Errorf("unexpected arguments to %s: %v", f.Name(), f.Args())
	}
	return nil
}

func configure(ctx context.Context, store config.Store, kind string, args []string, in *bufio.Reader, out, stderr io.Writer) error {
	if len(args) == 0 {
		return fmt.Errorf("choose a %s subcommand; see rexfold help", kind)
	}
	sub := args[0]
	if kind == "source" && sub != "add" {
		return errors.New("the source subcommand is add")
	}
	if sub == "add" {
		return addSource(ctx, store, kind, args[1:], in, out, stderr)
	}
	f := flags(kind+" "+sub, stderr)
	switch sub {
	case "list":
		if err := parse(f, args[1:]); err != nil {
			return err
		}
		cfg, err := store.Load()
		if err != nil {
			return err
		}
		for _, p := range cfg.Projects {
			fmt.Fprintf(out, "%s  %s\n", p.Name, p.ID)
			for _, s := range p.Sources {
				fmt.Fprintf(out, "  %s  %s  %s\n", s.Alias, s.Address, s.SessionID)
			}
		}
		if len(cfg.Projects) == 0 {
			fmt.Fprintln(out, "No projects yet. Run rexfold project add.")
		}
		return nil
	case "rename", "move":
		selector := f.String("project", "", "project name or ID")
		var value *string
		if sub == "rename" {
			value = f.String("name", "", "new project name")
		} else {
			value = f.String("before", "", "destination project name or ID; omit to move last")
		}
		if err := parse(f, args[1:]); err != nil {
			return err
		}
		if *selector == "" {
			return errors.New("--project is required")
		}
		err := store.Update(func(cfg *config.Config) error {
			i := index(cfg.Projects, *selector)
			if i < 0 {
				return errors.New("project not found")
			}
			if sub == "rename" {
				cfg.Projects[i].Name = *value
				return nil
			}
			if index(cfg.Projects, *value) == i {
				return nil
			}
			p := cfg.Projects[i]
			cfg.Projects = slices.Delete(cfg.Projects, i, i+1)
			destination := len(cfg.Projects)
			if *value != "" {
				destination = index(cfg.Projects, *value)
				if destination < 0 {
					return errors.New("destination project not found")
				}
			}
			cfg.Projects = slices.Insert(cfg.Projects, destination, p)
			return nil
		})
		return saved(out, err)
	default:
		return fmt.Errorf("unknown project subcommand %q", sub)
	}
}

func index(projects []config.Project, selector string) int {
	// Prefer an exact ID over a name that happens to look like one.
	if i := slices.IndexFunc(projects, func(p config.Project) bool { return p.ID == selector }); i >= 0 {
		return i
	}
	return slices.IndexFunc(projects, func(p config.Project) bool { return p.Name == selector })
}

func saved(out io.Writer, err error) error {
	if err != nil {
		return err
	}
	fmt.Fprintln(out, "Saved. If RexFold is running, stop and start it to apply the change.")
	return nil
}

func addSource(ctx context.Context, store config.Store, kind string, args []string, in *bufio.Reader, out, stderr io.Writer) error {
	f := flags(kind+" add", stderr)
	alias := f.String("alias", "", "name to show for the source")
	raw := f.String("address", "", "authorized unix://, http://, or https:// Rex address")
	sessionID := f.String("session-id", "", "exact upstream session ID (omit to list and choose)")
	project, id := "", ""
	if kind == "project" {
		f.StringVar(&project, "name", "", "project name")
		f.StringVar(&id, "id", "", "preserve this project session ID when migrating")
	} else {
		f.StringVar(&project, "project", "", "project name or ID")
	}
	if err := parse(f, args); err != nil {
		return err
	}
	cfg, err := store.Load()
	if err != nil {
		return err
	}
	if project == "" {
		title := "Project name"
		if kind == "source" {
			if len(cfg.Projects) == 0 {
				return errors.New("add a project first")
			}
			for _, p := range cfg.Projects {
				fmt.Fprintf(out, "  %s  %s\n", p.Name, p.ID)
			}
			title = "Project name or ID"
		}
		if err := question(in, out, title, &project); err != nil {
			return err
		}
	}
	if kind == "source" {
		i := index(cfg.Projects, project)
		if i < 0 {
			return errors.New("project not found")
		}
		project = cfg.Projects[i].ID
	} else if !config.ValidName(project) || index(cfg.Projects, project) >= 0 {
		return errors.New("a unique valid project name is required")
	}
	if *alias == "" {
		if err := question(in, out, "Source alias", alias); err != nil {
			return err
		}
	}
	if !config.ValidName(*alias) {
		return errors.New("invalid source alias")
	}
	if *raw == "" {
		if err := question(in, out, "Authorized Rex address (unix://, http://, or https://)", raw); err != nil {
			return err
		}
	}
	address, err := config.CanonicalAddress(*raw)
	if err != nil {
		return err
	}
	if address == "http://"+cfg.Address() {
		return errors.New("RexFold cannot be its own source")
	}
	probe, done := context.WithTimeout(ctx, 4*time.Second)
	client, err := rex.Dial(probe, address)
	if err != nil {
		done()
		return fmt.Errorf("could not connect to the authorized Rex address: %w", err)
	}
	defer client.Close()
	sessions, err := relay.ListSessions(probe, client)
	done()
	if err != nil {
		return fmt.Errorf("could not list upstream sessions: %w", err)
	}
	if len(sessions) == 0 {
		return errors.New("the upstream has no sessions to choose")
	}
	if *sessionID == "" {
		for i, s := range sessions {
			fmt.Fprintf(out, "  %d. %s  %s\n", i+1, s.Label, config.CleanLabel(s.ID))
		}
		var selected string
		if err := question(in, out, "Session number", &selected); err != nil {
			return err
		}
		i, err := strconv.Atoi(selected)
		if err != nil || i < 1 || i > len(sessions) {
			return errors.New("invalid session selection")
		}
		*sessionID = sessions[i-1].ID
	}
	if !hasSession(sessions, *sessionID) {
		return errors.New("the exact upstream session ID was not found")
	}
	check, done := context.WithTimeout(ctx, 4*time.Second)
	defer done()
	if err := inspectSession(check, client, *sessionID); err != nil {
		return fmt.Errorf("could not attach to the exact upstream session: %w", err)
	}
	if err := relay.CheckCapabilities(check, client); err != nil {
		return fmt.Errorf("upstream is missing required Rex capabilities: %w", err)
	}
	source := config.Source{Alias: *alias, Address: address, SessionID: *sessionID}
	if kind == "project" && id == "" {
		id = config.NewID("session:")
	}
	err = store.Update(func(cfg *config.Config) error {
		if kind == "project" {
			cfg.Projects = append(cfg.Projects, config.Project{ID: id, Name: project, Sources: []config.Source{source}})
		} else {
			i := index(cfg.Projects, project)
			if i < 0 {
				return errors.New("project no longer exists")
			}
			cfg.Projects[i].Sources = append(cfg.Projects[i].Sources, source)
		}
		return nil
	})
	return saved(out, err)
}

func question(in *bufio.Reader, out io.Writer, label string, value *string) error {
	fmt.Fprintf(out, "%s: ", label)
	line, err := in.ReadString('\n')
	if err != nil && !(errors.Is(err, io.EOF) && len(line) > 0) {
		return errors.New("input cancelled; configuration was not changed")
	}
	*value = strings.TrimSpace(line)
	if *value == "" {
		return errors.New("input cancelled; configuration was not changed")
	}
	return nil
}
