package doctor

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"strconv"
	"strings"
	"time"
)

// Kubectl reads a cluster by running kubectl, so it works with every authentication method of the kubeconfig.
type Kubectl struct {
	KubeConfig     string
	RequestTimeout time.Duration
}

func (k Kubectl) run(args ...string) ([]byte, error) {
	timeout := k.RequestTimeout
	if timeout == 0 {
		timeout = 30 * time.Second
	}
	ctx, cancel := context.WithTimeout(context.Background(), timeout+15*time.Second)
	defer cancel()

	args = append(args, "--request-timeout="+timeout.String())
	cmd := exec.CommandContext(ctx, "kubectl", args...)
	if k.KubeConfig != "" {
		cmd.Env = append(os.Environ(), "KUBECONFIG="+k.KubeConfig)
	}
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	output, err := cmd.Output()
	if err != nil {
		message := strings.TrimSpace(stderr.String())
		switch {
		case strings.Contains(message, "Forbidden"):
			return nil, fmt.Errorf("%w: %s", ErrForbidden, message)
		case strings.Contains(message, "NotFound"):
			return nil, fmt.Errorf("%w: %s", ErrNotFound, message)
		case strings.Contains(message, "doesn't have a resource type"):
			return nil, fmt.Errorf("%w: %s", ErrNotFound, message)
		}
		return nil, fmt.Errorf("kubectl %s: %w: %s", strings.Join(args, " "), err, message)
	}
	return output, nil
}

func (k Kubectl) List(resource, namespace, selector string) ([]Object, error) {
	args := []string{"get", resource, "-o", "json"}
	if namespace == "" {
		args = append(args, "-A")
	} else {
		args = append(args, "-n", namespace)
	}
	if selector != "" {
		args = append(args, "-l", selector)
	}
	output, err := k.run(args...)
	if err != nil {
		if isMissingResourceType(err) {
			return nil, nil
		}
		return nil, err
	}
	var list struct {
		Items []Object `json:"items"`
	}
	if err := json.Unmarshal(output, &list); err != nil {
		return nil, fmt.Errorf("cannot read the list of %s: %w", resource, err)
	}
	return list.Items, nil
}

func (k Kubectl) Get(resource, namespace, name string) (Object, error) {
	args := []string{"get", resource, name, "-o", "json"}
	if namespace != "" {
		args = append(args, "-n", namespace)
	}
	output, err := k.run(args...)
	if err != nil {
		return nil, err
	}
	var object Object
	if err := json.Unmarshal(output, &object); err != nil {
		return nil, fmt.Errorf("cannot read %s %s: %w", resource, name, err)
	}
	return object, nil
}

func (k Kubectl) Raw(path string) (time.Duration, error) {
	start := time.Now()
	_, err := k.run("get", "--raw", path)
	return time.Since(start), err
}

func (k Kubectl) Logs(namespace, pod, container string, previous bool, tail int) (string, error) {
	args := []string{"logs", pod, "-n", namespace, "-c", container, "--tail=" + strconv.Itoa(tail)}
	if previous {
		args = append(args, "--previous")
	}
	output, err := k.run(args...)
	return string(output), err
}

func isMissingResourceType(err error) bool {
	return strings.Contains(err.Error(), "doesn't have a resource type")
}
