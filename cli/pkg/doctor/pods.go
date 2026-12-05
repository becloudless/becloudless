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
	fix      []string
}

// diagnosePod looks at the container states, the phase and the age of a pod.
func diagnosePod(pod Object, o Options, now time.Time) (podProblem, bool) {
	phase := pod.String("status", "phase")
	if phase == "Succeeded" || pod.String("metadata", "deletionTimestamp") != "" {
		return podProblem{}, false
	}
	logs := fmt.Sprintf("kubectl -n %s logs %s --previous", pod.Namespace(), pod.Name())
	describe := describeCommand("pod", pod.Namespace(), pod.Name())
	created := pod.Time("metadata", "creationTimestamp")

	restarts := 0
	var lastFinished time.Time
	lastState := ""
	terminated := ""
	statuses := append(pod.Slice("status", "initContainerStatuses"), pod.Slice("status", "containerStatuses")...)
	for _, item := range statuses {
		m, ok := item.(map[string]any)
		if !ok {
			continue
		}
		status := Object(m)
		restarts += int(status.Number("restartCount"))
		if finished := status.Time("lastState", "terminated", "finishedAt"); finished.After(lastFinished) {
			lastFinished = finished
			lastState = fmt.Sprintf("%s, exit code %d", status.String("lastState", "terminated", "reason"), int(status.Number("lastState", "terminated", "exitCode")))
		}
		if reason := status.String("state", "terminated", "reason"); reason != "" && reason != "Completed" && terminated == "" {
			terminated = fmt.Sprintf("container %s: %s, exit code %d", status.String("name"), reason, int(status.Number("state", "terminated", "exitCode")))
		}
		switch reason := status.String("state", "waiting", "reason"); reason {
		case "CrashLoopBackOff":
			return podProblem{SeverityError, fmt.Sprintf("container %s is in CrashLoopBackOff after %d restarts (last exit: %s)", status.String("name"), int(status.Number("restartCount")), lastState), []string{logs, describe}}, true
		case "ImagePullBackOff", "ErrImagePull", "InvalidImageName", "CreateContainerConfigError", "CreateContainerError", "RunContainerError":
			return podProblem{SeverityError, fmt.Sprintf("container %s cannot start: %s %s", status.String("name"), reason, status.String("state", "waiting", "message")), []string{describe}}, true
		}
	}

	switch phase {
	case "Pending":
		if age := now.Sub(created); !created.IsZero() && age > o.PendingAfter {
			reason := "not scheduled or its containers are not created"
			if c, ok := pod.Condition("PodScheduled"); ok && c.Status == "False" {
				reason = c.Reason + ": " + c.Message
			}
			return podProblem{SeverityError, fmt.Sprintf("Pending for %s (%s)", formatAge(age), reason), []string{describe}}, true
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
			return podProblem{SeverityWarning, fmt.Sprintf("Failed for %s (%s)", formatAge(age), detail), []string{logs, fmt.Sprintf("kubectl -n %s delete pod %s", pod.Namespace(), pod.Name())}}, true
		}
	case "Running":
		if restarts >= o.RestartThreshold && now.Sub(lastFinished) < o.RestartWindow {
			return podProblem{SeverityWarning, fmt.Sprintf("restarted %d times, last %s ago (%s)", restarts, formatAge(now.Sub(lastFinished)), lastState), []string{logs, describe}}, true
		}
		if c, ok := pod.Condition("Ready"); ok && c.Status == "False" && !c.LastTransition.IsZero() && now.Sub(c.LastTransition) > o.PendingAfter {
			return podProblem{SeverityWarning, fmt.Sprintf("not ready for %s (%s)", formatAge(now.Sub(c.LastTransition)), strings.TrimSpace(c.Reason+" "+c.Message)), []string{describe}}, true
		}
	}
	return podProblem{}, false
}

func podFinding(check string, pod Object, problem podProblem, cause string) Finding {
	return Finding{
		Check:     check,
		Severity:  problem.severity,
		Namespace: pod.Namespace(),
		Object:    pod.Ref(),
		Message:   problem.message,
		Cause:     cause,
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
		if problem, bad := diagnosePod(pod, env.Options, env.Now()); bad {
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
		if problem, bad := diagnosePod(pod, env.Options, env.Now()); bad {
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
