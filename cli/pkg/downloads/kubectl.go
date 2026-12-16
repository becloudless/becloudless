package downloads

import (
	"bufio"
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"os/exec"
	"regexp"
	"strconv"
	"time"

	"github.com/n0rad/go-erlog/data"
	"github.com/n0rad/go-erlog/errs"
)

// Kubectl runs kubectl against a cluster; empty values use the default configuration of kubectl.
type Kubectl struct {
	Kubeconfig string
	Context    string
}

func (k Kubectl) args(extra ...string) []string {
	var args []string
	if k.Kubeconfig != "" {
		args = append(args, "--kubeconfig", k.Kubeconfig)
	}
	if k.Context != "" {
		args = append(args, "--context", k.Context)
	}
	return append(args, extra...)
}

// SecretFields returns the decoded fields of a secret.
func (k Kubectl) SecretFields(ctx context.Context, namespace, name string) (map[string]string, error) {
	command := exec.CommandContext(ctx, "kubectl", k.args("-n", namespace, "get", "secret", name, "-o", "json")...)
	var stderr bytes.Buffer
	command.Stderr = &stderr
	output, err := command.Output()
	if err != nil {
		return nil, errs.WithEF(err, data.WithField("secret", name).WithField("namespace", namespace).WithField("stderr", stderr.String()), "Failed to get the secret")
	}
	var secret struct {
		Data map[string]string `json:"data"`
	}
	if err := json.Unmarshal(output, &secret); err != nil {
		return nil, errs.WithE(err, "Failed to parse the secret")
	}
	fields := make(map[string]string, len(secret.Data))
	for key, value := range secret.Data {
		decoded, err := base64.StdEncoding.DecodeString(value)
		if err != nil {
			return nil, errs.WithEF(err, data.WithField("field", key), "Failed to decode a field of the secret")
		}
		fields[key] = string(decoded)
	}
	return fields, nil
}

var forwardingLine = regexp.MustCompile(`Forwarding from 127\.0\.0\.1:(\d+) ->`)

// PortForward forwards a free local port to the port of a target (`svc/name`) and returns it. stop closes the forward.
func (k Kubectl) PortForward(ctx context.Context, namespace, target string, port int) (int, func(), error) {
	forwardCtx, cancel := context.WithCancel(ctx)
	command := exec.CommandContext(forwardCtx, "kubectl", k.args("-n", namespace, "port-forward", target, ":"+strconv.Itoa(port))...)
	var stderr bytes.Buffer
	command.Stderr = &stderr
	stdout, err := command.StdoutPipe()
	if err != nil {
		cancel()
		return 0, nil, errs.WithE(err, "Failed to read the port-forward output")
	}
	if err := command.Start(); err != nil {
		cancel()
		return 0, nil, errs.WithE(err, "Failed to start kubectl port-forward")
	}
	stop := func() {
		cancel()
		_ = command.Wait()
	}

	found := make(chan int, 1)
	go func() {
		scanner := bufio.NewScanner(stdout)
		reported := false
		for scanner.Scan() { // drained until the end, a full pipe would block kubectl
			if match := forwardingLine.FindStringSubmatch(scanner.Text()); match != nil && !reported {
				if local, err := strconv.Atoi(match[1]); err == nil {
					found <- local
					reported = true
				}
			}
		}
		close(found)
	}()

	select {
	case local, ok := <-found:
		if !ok {
			stop()
			return 0, nil, errs.WithF(data.WithField("target", target).WithField("stderr", stderr.String()), "kubectl port-forward exited")
		}
		return local, stop, nil
	case <-time.After(30 * time.Second):
		stop()
		return 0, nil, errs.WithF(data.WithField("target", target).WithField("stderr", stderr.String()), "Timeout waiting for kubectl port-forward")
	case <-ctx.Done():
		stop()
		return 0, nil, errs.WithE(ctx.Err(), "Interrupted")
	}
}
