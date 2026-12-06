package doctor

import (
	"fmt"
	"sort"
	"strings"
	"time"
)

// podProblem is what is wrong with a pod.
type podProblem struct {
	severity Severity
	message  string
	cause    string
	logs     []string
	fix      []string
}

// diagnosePod looks at the container states, the phase and the age of a pod.
func diagnosePod(pod Object, env *Env) (podProblem, bool) {
	o, now := env.Options, env.Now()
	phase := pod.String("status", "phase")
	if phase == "Succeeded" || pod.String("metadata", "deletionTimestamp") != "" {
		return podProblem{}, false
	}
	logs := fmt.Sprintf("kubectl -n %s logs %s --previous", pod.Namespace(), pod.Name())
	describe := describeCommand("pod", pod.Namespace(), pod.Name())
	created := pod.Time("metadata", "creationTimestamp")

	restarts := 0
	var latest containerState
	terminated := ""
	var crashing []containerState
	var unstartable *containerState
	for _, c := range containerStates(pod) {
		restarts += c.restarts
		if c.last.finished.After(latest.last.finished) {
			latest = c
		}
		if c.terminated != "" && terminated == "" {
			terminated = fmt.Sprintf("%s: %s, exit code %d", c.label(), c.terminated, c.exitCode)
		}
		switch c.waiting {
		case "CrashLoopBackOff":
			crashing = append(crashing, c)
		case "ImagePullBackOff", "ErrImagePull", "InvalidImageName", "CreateContainerConfigError", "CreateContainerError", "RunContainerError":
			if unstartable == nil {
				unstartable = &c
			}
		}
	}

	if len(crashing) > 0 {
		var messages []string
		fix := []string{}
		for _, c := range crashing {
			messages = append(messages, fmt.Sprintf("%s is in CrashLoopBackOff after %d restarts (last exit: %s)", c.label(), c.restarts, c.last))
			fix = append(fix, containerLogsCommand(pod, c.name))
		}
		cause, lines := env.crashCause(pod, crashing[0])
		fix = append(fix, describe)
		if crashing[0].last.reason == "OOMKilled" {
			fix = append(fix, fmt.Sprintf("raise resources.limits.memory of %s in the chart values", crashing[0].label()))
		}
		return podProblem{severity: SeverityError, message: strings.Join(messages, "; "), cause: cause, logs: lines, fix: fix}, true
	}
	if unstartable != nil {
		return podProblem{severity: SeverityError, message: fmt.Sprintf("%s cannot start: %s %s", unstartable.label(), unstartable.waiting, unstartable.message), fix: []string{describe}}, true
	}

	switch phase {
	case "Pending":
		if age := now.Sub(created); !created.IsZero() && age > o.PendingAfter {
			reason := "not scheduled or its containers are not created"
			if c, ok := pod.Condition("PodScheduled"); ok && c.Status == "False" {
				reason = c.Reason + ": " + c.Message
			}
			return podProblem{severity: SeverityError, message: fmt.Sprintf("Pending for %s (%s)", formatAge(age), reason), fix: []string{describe}}, true
		}
	case "Failed":
		if age := now.Sub(created); !created.IsZero() && age > o.FailedPodAfter {
			detail := strings.Trim(pod.String("status", "reason")+": "+pod.String("status", "message"), ": ")
			if detail == "" {
				detail = terminated
			}
			if detail == "" {
				detail = "see the containers"
			}
			return podProblem{severity: SeverityWarning, message: fmt.Sprintf("Failed for %s (%s)", formatAge(age), detail), fix: []string{logs, fmt.Sprintf("kubectl -n %s delete pod %s", pod.Namespace(), pod.Name())}}, true
		}
	case "Running":
		if restarts >= o.RestartThreshold && now.Sub(latest.last.finished) < o.RestartWindow {
			cause, lines := env.crashCause(pod, latest)
			return podProblem{
				severity: SeverityWarning,
				message:  fmt.Sprintf("restarted %d times, last %s ago (%s, last exit: %s)", restarts, formatAge(now.Sub(latest.last.finished)), latest.label(), latest.last),
				cause:    cause,
				logs:     lines,
				fix:      []string{containerLogsCommand(pod, latest.name), describe},
			}, true
		}
		if c, ok := pod.Condition("Ready"); ok && c.Status == "False" && !c.LastTransition.IsZero() && now.Sub(c.LastTransition) > o.PendingAfter {
			return podProblem{severity: SeverityWarning, message: fmt.Sprintf("not ready for %s (%s)", formatAge(now.Sub(c.LastTransition)), strings.TrimSpace(c.Reason+" "+c.Message)), fix: []string{describe}}, true
		}
	}
	return podProblem{}, false
}

func podFinding(check string, pod Object, problem podProblem, cause string) Finding {
	if problem.cause != "" {
		cause = strings.Trim(cause+"; "+problem.cause, "; ")
	}
	return Finding{
		Check:     check,
		Severity:  problem.severity,
		Namespace: pod.Namespace(),
		Object:    pod.Ref(),
		Message:   problem.message,
		Cause:     cause,
		Logs:      problem.logs,
		Fix:       problem.fix,
		Key:       "pod:" + pod.Ref(),
	}
}

// fluxControllers reports the Flux controllers that crash or do not run: nothing reconciles while they are down.
type fluxControllers struct{}

func (fluxControllers) Name() string { return "flux-controllers" }

func (c fluxControllers) Run(env *Env) ([]Finding, error) {
	pods, err := env.List("pods", env.Options.FluxNamespace, "")
	if err != nil {
		return nil, err
	}
	var findings []Finding
	for _, pod := range pods {
		if problem, bad := diagnosePod(pod, env); bad {
			findings = append(findings, podFinding(c.Name(), pod, problem,
				"a Flux controller that restarts or does not run reconciles nothing (or loses its actions): every release of the cluster is affected; a slow API or an out of memory kill are the usual causes"))
		}
	}
	return findings, nil
}

// stalePods reports the pods that are stuck: pending, crash looping, failing to pull their image, evicted...
type stalePods struct{}

func (stalePods) Name() string { return "stale-pods" }

func (c stalePods) Run(env *Env) ([]Finding, error) {
	pods, err := env.List("pods", "", "")
	if err != nil {
		return nil, err
	}
	var findings []Finding
	for _, pod := range pods {
		if problem, bad := diagnosePod(pod, env); bad {
			findings = append(findings, podFinding(c.Name(), pod, problem, ""))
		}
	}
	return findings, nil
}

// staleJobs reports the failed Jobs that nothing removes: they keep the Job failed alerts firing.
// The Jobs of a namespace are reported together (a failing CronJob leaves many of them).
type staleJobs struct{}

func (staleJobs) Name() string { return "stale-jobs" }

func (c staleJobs) Run(env *Env) ([]Finding, error) {
	jobs, err := env.List("jobs.batch", "", "")
	if err != nil {
		return nil, err
	}
	byNamespace := map[string][]string{}
	oldest := map[string]time.Duration{}
	for _, job := range jobs {
		failed, ok := job.Condition("Failed")
		if !ok || failed.Status != "True" || job.Path("spec", "ttlSecondsAfterFinished") != nil {
			continue
		}
		byNamespace[job.Namespace()] = append(byNamespace[job.Namespace()], job.Name())
		if age := env.Now().Sub(failed.LastTransition); age > oldest[job.Namespace()] {
			oldest[job.Namespace()] = age
		}
	}

	var findings []Finding
	for namespace, names := range byNamespace {
		sort.Strings(names)
		findings = append(findings, Finding{
			Check:     c.Name(),
			Severity:  SeverityWarning,
			Namespace: namespace,
			Object:    namespace,
			Message:   fmt.Sprintf("%d failed Job(s) have no ttlSecondsAfterFinished (the oldest failed %s ago): %s", len(names), formatAge(oldest[namespace]), strings.Join(names, ", ")),
			Cause:     "a failed Job without a TTL is never deleted, so the Job failed alert keeps firing even when the next run works",
			Fix: []string{
				fmt.Sprintf("kubectl -n %s delete job %s", namespace, strings.Join(names, " ")),
				"set ttlSecondsAfterFinished in the Job template so it cleans itself",
			},
		})
	}
	return findings, nil
}
