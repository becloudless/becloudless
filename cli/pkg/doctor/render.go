package doctor

import (
	"encoding/json"
	"fmt"
	"io"
	"sort"
	"strings"
)

// WriteJSON writes the findings and the count of each severity.
func (r Report) WriteJSON(w io.Writer) error {
	findings := r.Findings
	if findings == nil {
		findings = []Finding{}
	}
	encoder := json.NewEncoder(w)
	encoder.SetIndent("", "  ")
	return encoder.Encode(struct {
		Summary  map[string]int `json:"summary"`
		Findings []Finding      `json:"findings"`
	}{
		Summary:  map[string]int{"error": r.Count(SeverityError), "warning": r.Count(SeverityWarning), "info": r.Count(SeverityInfo)},
		Findings: findings,
	})
}

// WriteText writes the findings grouped by namespace (the app), the worst first. The suggested commands are only
// shown with fix.
func (r Report) WriteText(w io.Writer, fix bool) {
	if len(r.Findings) == 0 {
		fmt.Fprintln(w, "No problem found.")
		return
	}

	groups := map[string][]Finding{}
	worst := map[string]Severity{}
	for _, finding := range r.Findings {
		group := finding.Namespace
		if group == "" {
			group = "cluster"
		}
		groups[group] = append(groups[group], finding)
		if finding.Severity > worst[group] {
			worst[group] = finding.Severity
		}
	}
	names := make([]string, 0, len(groups))
	for name := range groups {
		names = append(names, name)
	}
	sort.Slice(names, func(i, j int) bool {
		if worst[names[i]] != worst[names[j]] {
			return worst[names[i]] > worst[names[j]]
		}
		return names[i] < names[j]
	})

	for _, name := range names {
		fmt.Fprintf(w, "\n%s\n", name)
		for _, finding := range groups[name] {
			fmt.Fprintf(w, "  [%s] %s: %s\n", strings.ToUpper(finding.Severity.String()), finding.Check, finding.Object)
			fmt.Fprintf(w, "      %s\n", finding.Message)
			if finding.Cause != "" {
				fmt.Fprintf(w, "      cause: %s\n", finding.Cause)
			}
			if len(finding.Logs) > 0 {
				fmt.Fprintln(w, "      last logs:")
				for _, line := range finding.Logs {
					fmt.Fprintf(w, "        | %s\n", line)
				}
			}
			if len(finding.Blocks) > 0 {
				fmt.Fprintf(w, "      blocks %d: %s\n", len(finding.Blocks), strings.Join(finding.Blocks, ", "))
			}
			if fix && len(finding.Fix) > 0 {
				fmt.Fprintln(w, "      fix:")
				for _, line := range finding.Fix {
					fmt.Fprintf(w, "        %s\n", line)
				}
			}
		}
	}
	fmt.Fprintf(w, "\n%d errors, %d warnings, %d info\n", r.Count(SeverityError), r.Count(SeverityWarning), r.Count(SeverityInfo))
	if !fix && r.hasFix() {
		fmt.Fprintln(w, "Run with --fix to see the suggested commands.")
	}
}

func (r Report) hasFix() bool {
	for _, finding := range r.Findings {
		if len(finding.Fix) > 0 {
			return true
		}
	}
	return false
}
