package kube

import (
	"testing"

	"github.com/becloudless/becloudless/pkg/flux"
	"github.com/stretchr/testify/require"
)

func TestAppsHelmReleaseResourcesIncludesAndMarksLimitRanges(t *testing.T) {
	appsHr := appsHelmRelease{
		Metadata: flux.Metadata{Name: "apps", Namespace: "bcl"},
	}
	docs := []map[string]any{
		{
			"apiVersion": "v1",
			"kind":       "LimitRange",
			"metadata":   map[string]any{"name": "default-container-requests", "namespace": "kube-system"},
		},
	}

	resources := appsHelmReleaseResources(docs, appsHr)

	require.Len(t, resources, 2)
	require.Equal(t, "Namespace", resources[0]["kind"])
	require.Equal(t, "bcl", nestedValue(resources[0], "metadata", "name"))
	require.Equal(t, "LimitRange", resources[1]["kind"])
	require.Equal(t, "apps", nestedValue(resources[1], "metadata", "annotations", "meta.helm.sh/release-name"))
	require.Equal(t, "bcl", nestedValue(resources[1], "metadata", "annotations", "meta.helm.sh/release-namespace"))
}
