package doctor

import (
	"fmt"
	"strings"
	"time"
)

// termination is how a container ended the last time.
type termination struct {
	reason   string
	exitCode int
	message  string
	started  time.Time
	finished time.Time
}

func (t termination) known() bool { return t.reason != "" || !t.finished.IsZero() }

func (t termination) String() string {
	switch {
	case !t.known():
		return "unknown"
	case t.reason == "":
		return fmt.Sprintf("exit code %d", t.exitCode)
	}
	return fmt.Sprintf("%s, exit code %d", t.reason, t.exitCode)
}

// ran is how long the container lived before it ended, zero when unknown.
func (t termination) ran() time.Duration {
	if t.started.IsZero() || t.finished.IsZero() || t.finished.Before(t.started) {
		return 0
	}
	return t.finished.Sub(t.started)
}

// containerState is what the status of a pod says about one of its containers.
type containerState struct {
	name     string
	init     bool
	restarts int
	waiting  string
	message  string
	last     termination
	// terminated is the reason of the current state when the container is ended and did not succeed.
	terminated string
	exitCode   int
}

func (c containerState) label() string {
	if c.init {
		return "init container " + c.name
	}
	return "container " + c.name
}

// containerStates lists the init containers then the containers of a pod.
func containerStates(pod Object) []containerState {
	var states []containerState
	for _, group := range []struct {
		key  string
		init bool
	}{{"initContainerStatuses", true}, {"containerStatuses", false}} {
		for _, item := range pod.Slice("status", group.key) {
			m, ok := item.(map[string]any)
			if !ok {
				continue
			}
			status := Object(m)
			state := containerState{
				name:     status.String("name"),
				init:     group.init,
				restarts: int(status.Number("restartCount")),
				waiting:  status.String("state", "waiting", "reason"),
				message:  status.String("state", "waiting", "message"),
				last: termination{
					reason:   status.String("lastState", "terminated", "reason"),
					exitCode: int(status.Number("lastState", "terminated", "exitCode")),
					message:  status.String("lastState", "terminated", "message"),
					started:  status.Time("lastState", "terminated", "startedAt"),
					finished: status.Time("lastState", "terminated", "finishedAt"),
				},
			}
			if reason := status.String("state", "terminated", "reason"); reason != "" && reason != "Completed" {
				state.terminated = reason
				state.exitCode = int(status.Number("state", "terminated", "exitCode"))
			}
			states = append(states, state)
		}
	}
	return states
}

func containerSpec(pod Object, name string) Object {
	for _, key := range []string{"containers", "initContainers"} {
		for _, item := range pod.Slice("spec", key) {
			if m, ok := item.(map[string]any); ok && Object(m).String("name") == name {
				return Object(m)
			}
		}
	}
	return nil
}

// exitHint explains an exit of a container, when the reason or the code tell something.
func exitHint(pod Object, c containerState) string {
	t := c.last
	switch {
	case t.reason == "OOMKilled":
		if limit := containerSpec(pod, c.name).String("resources", "limits", "memory"); limit != "" {
			return fmt.Sprintf("the container uses more than its memory limit (%s): raise resources.limits.memory or fix the memory use", limit)
		}
		return "the container is out of memory and has no memory limit: the node (or the pod cgroup) ran out of memory"
	case t.reason == "ContainerCannotRun" || t.reason == "StartError":
		return "the runtime cannot start the process: " + strings.TrimSpace(t.message)
	case t.exitCode == 137:
		return "killed with SIGKILL: a failing liveness or startup probe, or the node out of memory"
	case t.exitCode == 143:
		return "stopped with SIGTERM: the kubelet stopped it (failing probe, eviction or a rollout)"
	case t.exitCode == 139:
		return "the process crashed (segmentation fault)"
	case t.exitCode == 127:
		return "the command is not found in the image: check command, args and the entrypoint"
	case t.exitCode == 126:
		return "the command cannot be executed: check its permissions and that it is an executable of the image"
	case t.known() && t.exitCode == 0 && t.reason != "":
		return "the process exits successfully: a container must stay in the foreground (use a Job for a task that ends)"
	case t.exitCode != 0:
		return fmt.Sprintf("the process exits with code %d: the logs tell why", t.exitCode)
	}
	return ""
}

// crashCause gathers what explains a crash: the exit, how long the container lived, the probe that kills it
// and the last log lines.
func (e *Env) crashCause(pod Object, c containerState) (string, []string) {
	var parts []string
	if hint := exitHint(pod, c); hint != "" {
		parts = append(parts, hint)
	}
	if ran := c.last.ran(); ran > 0 {
		if ran < 30*time.Second {
			parts = append(parts, fmt.Sprintf("it lives only %s: it fails at start (configuration, missing dependency or permission)", formatAge(ran)))
		} else {
			parts = append(parts, fmt.Sprintf("it lived %s before the failure: it works then breaks (a probe, a dependency or the memory)", formatAge(ran)))
		}
	}
	if probe := e.probeFailure(pod); probe != "" {
		parts = append(parts, "the kubelet reports: "+probe)
	}
	if message := strings.TrimSpace(c.last.message); message != "" && c.last.reason != "ContainerCannotRun" && c.last.reason != "StartError" {
		parts = append(parts, "termination message: "+truncate(message, 300))
	}
	return strings.Join(parts, "; "), e.containerLogs(pod, c.name)
}

// probeFailure gives the last liveness or startup probe failure of a pod: they make the kubelet kill the container.
func (e *Env) probeFailure(pod Object) string {
	events, err := e.List("events", pod.Namespace(), "")
	if err != nil {
		return ""
	}
	var found string
	var foundAt time.Time
	for _, event := range events {
		if event.String("involvedObject", "name") != pod.Name() || event.String("reason") != "Unhealthy" {
			continue
		}
		message := event.String("message")
		if !strings.HasPrefix(message, "Liveness probe") && !strings.HasPrefix(message, "Startup probe") {
			continue
		}
		at := event.Time("lastTimestamp")
		if at.IsZero() {
			at = event.Time("eventTime")
		}
		if at.IsZero() {
			at = event.Time("metadata", "creationTimestamp")
		}
		if found == "" || at.After(foundAt) {
			found, foundAt = message, at
		}
	}
	return truncate(found, 300)
}

// containerLogs gives the last lines of the logs of the container that ended, never more than the options allow.
func (e *Env) containerLogs(pod Object, container string) []string {
	if e.Options.LogLines <= 0 || e.logFetches >= e.Options.MaxLogFetches {
		return nil
	}
	e.logFetches++
	text, err := e.Cluster.Logs(pod.Namespace(), pod.Name(), container, true, e.Options.LogLines)
	if err != nil || strings.TrimSpace(text) == "" {
		if text, err = e.Cluster.Logs(pod.Namespace(), pod.Name(), container, false, e.Options.LogLines); err != nil {
			return nil
		}
	}
	var lines []string
	for _, line := range strings.Split(text, "\n") {
		if line = strings.TrimRight(line, " \t\r"); line != "" {
			lines = append(lines, truncate(line, 240))
		}
	}
	if len(lines) > e.Options.LogLines {
		lines = lines[len(lines)-e.Options.LogLines:]
	}
	return lines
}

func truncate(text string, max int) string {
	runes := []rune(text)
	if len(runes) <= max {
		return text
	}
	return string(runes[:max]) + "..."
}

// containerLogsCommand is the command that reads the logs of the previous run of a container.
func containerLogsCommand(pod Object, container string) string {
	return fmt.Sprintf("kubectl -n %s logs %s -c %s --previous", pod.Namespace(), pod.Name(), container)
}
