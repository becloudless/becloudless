package doctor

import (
	"encoding/json"
	"fmt"
	"time"
)

// Object is a Kubernetes object decoded from JSON (or YAML).
type Object map[string]any

// Path walks the nested maps, nil is returned when a key is missing.
func (o Object) Path(keys ...string) any {
	var current any = map[string]any(o)
	for _, key := range keys {
		m, ok := current.(map[string]any)
		if !ok {
			return nil
		}
		current = m[key]
	}
	return current
}

func (o Object) String(keys ...string) string {
	s, _ := o.Path(keys...).(string)
	return s
}

func (o Object) Number(keys ...string) float64 {
	switch n := o.Path(keys...).(type) {
	case float64:
		return n
	case int:
		return float64(n)
	}
	return 0
}

func (o Object) Bool(keys ...string) bool {
	b, _ := o.Path(keys...).(bool)
	return b
}

func (o Object) Slice(keys ...string) []any {
	s, _ := o.Path(keys...).([]any)
	return s
}

func (o Object) Map(keys ...string) map[string]any {
	m, _ := o.Path(keys...).(map[string]any)
	return m
}

// Time parses an RFC3339 timestamp, the zero time is returned when it is missing.
func (o Object) Time(keys ...string) time.Time {
	t, _ := time.Parse(time.RFC3339, o.String(keys...))
	return t
}

func (o Object) Kind() string      { return o.String("kind") }
func (o Object) Name() string      { return o.String("metadata", "name") }
func (o Object) Namespace() string { return o.String("metadata", "namespace") }

func (o Object) Label(key string) string {
	s, _ := o.Path("metadata", "labels", key).(string)
	return s
}

// Ref is the `namespace/name` of the object (just the name for a cluster scoped one).
func (o Object) Ref() string {
	if o.Namespace() == "" {
		return o.Name()
	}
	return o.Namespace() + "/" + o.Name()
}

// Condition is an entry of status.conditions.
type Condition struct {
	Type           string
	Status         string
	Reason         string
	Message        string
	LastTransition time.Time
}

func (o Object) Condition(conditionType string) (Condition, bool) {
	for _, item := range o.Slice("status", "conditions") {
		m, ok := item.(map[string]any)
		if !ok {
			continue
		}
		c := Object(m)
		if c.String("type") != conditionType {
			continue
		}
		return Condition{
			Type:           conditionType,
			Status:         c.String("status"),
			Reason:         c.String("reason"),
			Message:        c.String("message"),
			LastTransition: c.Time("lastTransitionTime"),
		}, true
	}
	return Condition{}, false
}

// canonical gives a comparable text of any decoded value (maps are sorted by encoding/json).
func canonical(value any) string {
	b, err := json.Marshal(value)
	if err != nil {
		return "?"
	}
	return string(b)
}

// formatAge writes a duration the way an operator reads it (45s, 7m, 3h, 12d).
func formatAge(d time.Duration) string {
	switch {
	case d < time.Minute:
		return fmt.Sprintf("%ds", int(d.Seconds()))
	case d < time.Hour:
		return fmt.Sprintf("%dm", int(d.Minutes()))
	case d < 48*time.Hour:
		return fmt.Sprintf("%dh", int(d.Hours()))
	}
	return fmt.Sprintf("%dd", int(d.Hours()/24))
}
