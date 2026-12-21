package lldap

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strings"
	"sync"
	"time"

	"github.com/becloudless/becloudless/docker/misc/app-su/internal/lease"
)

const (
	LeaseAttributeName = "suleases"
	tokenMaxAge        = 30 * time.Minute
	maxResponseBytes   = 16 << 20
)

type Client struct {
	baseURL    string
	username   string
	password   string
	httpClient *http.Client
	now        func() time.Time

	mutex         sync.Mutex
	token         string
	tokenIssuedAt time.Time
}

func NewClient(baseURL string, username string, password string) *Client {
	return &Client{
		baseURL:    strings.TrimRight(baseURL, "/"),
		username:   username,
		password:   password,
		httpClient: &http.Client{Timeout: 20 * time.Second},
		now:        time.Now,
	}
}

type userAttributes []struct {
	Name  string   `json:"name"`
	Value []string `json:"value"`
}

func (attributes userAttributes) leaseValues() []string {
	for _, attribute := range attributes {
		if attribute.Name == LeaseAttributeName {
			return attribute.Value
		}
	}
	return []string{}
}

type snapshotResponse struct {
	Groups []struct {
		ID          int    `json:"id"`
		DisplayName string `json:"displayName"`
		Users       []struct {
			ID string `json:"id"`
		} `json:"users"`
	} `json:"groups"`
	Users []struct {
		ID         string         `json:"id"`
		Attributes userAttributes `json:"attributes"`
	} `json:"users"`
}

func (client *Client) Snapshot(ctx context.Context) (lease.Snapshot, error) {
	const query = `query Snapshot {
		groups { id displayName users { id } }
		users { id attributes { name value } }
	}`
	var response snapshotResponse
	if err := client.graphql(ctx, query, nil, &response); err != nil {
		return lease.Snapshot{}, err
	}

	snapshot := lease.Snapshot{Groups: map[string]lease.Group{}, UserLeases: map[string][]string{}}
	for _, group := range response.Groups {
		memberIDs := map[string]bool{}
		for _, member := range group.Users {
			memberIDs[strings.ToLower(member.ID)] = true
		}
		snapshot.Groups[group.DisplayName] = lease.Group{ID: group.ID, MemberIDs: memberIDs}
	}
	for _, user := range response.Users {
		snapshot.UserLeases[strings.ToLower(user.ID)] = user.Attributes.leaseValues()
	}
	return snapshot, nil
}

func (client *Client) UserLeases(ctx context.Context, userID string) ([]string, error) {
	const query = `query UserLeases($user: String!) { user(userId: $user) { attributes { name value } } }`
	var response struct {
		User struct {
			Attributes userAttributes `json:"attributes"`
		} `json:"user"`
	}
	if err := client.graphql(ctx, query, map[string]any{"user": userID}, &response); err != nil {
		return nil, err
	}
	return response.User.Attributes.leaseValues(), nil
}

// The attribute is a list: lldap replaces the whole list on insert, and an empty list is a removal.
func (client *Client) SetUserLeases(ctx context.Context, userID string, leaseValues []string) error {
	user := map[string]any{"id": userID}
	if len(leaseValues) == 0 {
		user["removeAttributes"] = []string{LeaseAttributeName}
	} else {
		user["insertAttributes"] = []map[string]any{{"name": LeaseAttributeName, "value": leaseValues}}
	}
	const mutation = `mutation UpdateUser($user: UpdateUserInput!) { updateUser(user: $user) { ok } }`
	return client.graphql(ctx, mutation, map[string]any{"user": user}, nil)
}

func (client *Client) AddUserToGroup(ctx context.Context, userID string, groupID int) error {
	const mutation = `mutation AddUserToGroup($user: String!, $group: Int!) { addUserToGroup(userId: $user, groupId: $group) { ok } }`
	return client.graphql(ctx, mutation, map[string]any{"user": userID, "group": groupID}, nil)
}

func (client *Client) RemoveUserFromGroup(ctx context.Context, userID string, groupID int) error {
	const mutation = `mutation RemoveUserFromGroup($user: String!, $group: Int!) { removeUserFromGroup(userId: $user, groupId: $group) { ok } }`
	return client.graphql(ctx, mutation, map[string]any{"user": userID, "group": groupID}, nil)
}

type graphqlResponse struct {
	Data   json.RawMessage `json:"data"`
	Errors []struct {
		Message string `json:"message"`
	} `json:"errors"`
}

func (client *Client) graphql(ctx context.Context, query string, variables map[string]any, result any) error {
	requestBody, err := json.Marshal(map[string]any{"query": query, "variables": variables})
	if err != nil {
		return err
	}

	statusCode, responseBody, err := client.authenticatedPost(ctx, "/api/graphql", requestBody)
	if err != nil {
		return err
	}
	if statusCode == http.StatusUnauthorized {
		client.forgetToken()
		statusCode, responseBody, err = client.authenticatedPost(ctx, "/api/graphql", requestBody)
		if err != nil {
			return err
		}
	}
	if statusCode != http.StatusOK {
		return fmt.Errorf("lldap graphql: status %d", statusCode)
	}

	var response graphqlResponse
	if err := json.Unmarshal(responseBody, &response); err != nil {
		return fmt.Errorf("lldap graphql: %w", err)
	}
	if len(response.Errors) > 0 {
		messages := make([]string, 0, len(response.Errors))
		for _, graphqlError := range response.Errors {
			messages = append(messages, graphqlError.Message)
		}
		return fmt.Errorf("lldap graphql: %s", strings.Join(messages, "; "))
	}
	if result == nil {
		return nil
	}
	return json.Unmarshal(response.Data, result)
}

func (client *Client) authenticatedPost(ctx context.Context, path string, body []byte) (int, []byte, error) {
	token, err := client.currentToken(ctx)
	if err != nil {
		return 0, nil, err
	}
	return client.post(ctx, path, body, token)
}

func (client *Client) currentToken(ctx context.Context) (string, error) {
	client.mutex.Lock()
	defer client.mutex.Unlock()

	if client.token != "" && client.now().Sub(client.tokenIssuedAt) < tokenMaxAge {
		return client.token, nil
	}

	loginBody, err := json.Marshal(map[string]string{"username": client.username, "password": client.password})
	if err != nil {
		return "", err
	}
	statusCode, responseBody, err := client.post(ctx, "/auth/simple/login", loginBody, "")
	if err != nil {
		return "", err
	}
	if statusCode != http.StatusOK {
		return "", fmt.Errorf("lldap login: status %d", statusCode)
	}
	var login struct {
		Token string `json:"token"`
	}
	if err := json.Unmarshal(responseBody, &login); err != nil || login.Token == "" {
		return "", fmt.Errorf("lldap login: no token in the response")
	}
	client.token = login.Token
	client.tokenIssuedAt = client.now()
	return client.token, nil
}

func (client *Client) forgetToken() {
	client.mutex.Lock()
	defer client.mutex.Unlock()
	client.token = ""
}

func (client *Client) post(ctx context.Context, path string, body []byte, bearerToken string) (int, []byte, error) {
	request, err := http.NewRequestWithContext(ctx, http.MethodPost, client.baseURL+path, bytes.NewReader(body))
	if err != nil {
		return 0, nil, err
	}
	request.Header.Set("Content-Type", "application/json")
	if bearerToken != "" {
		request.Header.Set("Authorization", "Bearer "+bearerToken)
	}
	response, err := client.httpClient.Do(request)
	if err != nil {
		return 0, nil, err
	}
	defer response.Body.Close()
	responseBody, err := io.ReadAll(io.LimitReader(response.Body, maxResponseBytes))
	return response.StatusCode, responseBody, err
}
