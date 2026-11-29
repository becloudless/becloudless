package registry

import (
	"strings"
	"testing"
)

func TestParseSortsAndFindsApps(t *testing.T) {
	appRegistry, err := Parse([]byte(`[
		{"id": "paperless", "url": "https://paperless.example.com/"},
		{"id": "forgejo", "url": "https://forgejo.example.com/", "logoutUrl": "https://forgejo.example.com/user/logout"}
	]`))
	if err != nil {
		t.Fatal(err)
	}

	apps := appRegistry.Apps()
	if len(apps) != 2 || apps[0].ID != "forgejo" || apps[1].ID != "paperless" {
		t.Fatalf("apps are not sorted by id: %+v", apps)
	}
	forgejo, found := appRegistry.Find("forgejo")
	if !found || forgejo.ElevationRedirectURL() != "https://forgejo.example.com/user/logout" {
		t.Fatalf("logout url must be the redirect: %+v", forgejo)
	}
	paperless, _ := appRegistry.Find("paperless")
	if paperless.ElevationRedirectURL() != "https://paperless.example.com/" {
		t.Fatalf("app url must be the redirect without logout url: %+v", paperless)
	}
	if _, found := appRegistry.Find("missing"); found {
		t.Fatal("unknown app found")
	}
}

func TestAppWithoutURLStaysOnThePageOfSu(t *testing.T) {
	appRegistry, err := Parse([]byte(`[{"id": "kube"}]`))
	if err != nil {
		t.Fatal(err)
	}
	kube, found := appRegistry.Find("kube")
	if !found || kube.ElevationRedirectURL() != "/" {
		t.Fatalf("an app without url must redirect to the page of app-su: %+v", kube)
	}
}

func TestParseRejectsInvalidEntries(t *testing.T) {
	testCases := map[string]string{
		"invalid id":    `[{"id": "Bad_Id", "url": "https://a.example.com/"}]`,
		"duplicate id":  `[{"id": "a", "url": "https://a.example.com/"}, {"id": "a", "url": "https://b.example.com/"}]`,
		"relative url":  `[{"id": "a", "url": "/app"}]`,
		"script scheme": `[{"id": "a", "url": "javascript:alert(1)"}]`,
		"bad logout":    `[{"id": "a", "url": "https://a.example.com/", "logoutUrl": "ftp://a.example.com/"}]`,
		"not json":      `nope`,
	}
	for name, content := range testCases {
		t.Run(name, func(t *testing.T) {
			if _, err := Parse([]byte(content)); err == nil {
				t.Fatalf("%s accepted", strings.TrimSpace(content))
			}
		})
	}
}

func TestIsElevatableBy(t *testing.T) {
	app := App{ID: "paperless", URL: "https://paperless.example.com/"}
	testCases := []struct {
		name     string
		groups   []string
		expected bool
	}{
		{"specific group", []string{"app_paperless", "su_paperless"}, true},
		{"all apps group", []string{"app_paperless", "su_all"}, true},
		{"no eligibility", []string{"app_paperless", "role_user"}, false},
		{"eligibility of another app", []string{"app_paperless", "su_forgejo"}, false},
		{"no login group", []string{"su_paperless"}, false},
		{"admin group alone", []string{"adm_paperless"}, false},
		{"nothing", nil, false},
	}
	for _, testCase := range testCases {
		t.Run(testCase.name, func(t *testing.T) {
			if actual := app.IsElevatableBy(testCase.groups); actual != testCase.expected {
				t.Fatalf("got %v, expected %v", actual, testCase.expected)
			}
		})
	}
}
