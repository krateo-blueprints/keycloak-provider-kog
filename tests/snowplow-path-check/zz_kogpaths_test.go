package pathtemplate

import (
	"context"
	"encoding/json"
	"os"
	"testing"
)

// Renders every apiserver path template of the keycloak-config-kog flow-binding RESTActions with sample data.
func TestKogPaths(t *testing.T) {
	raw, err := os.ReadFile(os.Getenv("KOG_PATHS"))
	if err != nil {
		t.Fatal(err)
	}
	var cases []struct {
		Name string
		Path string
		Data map[string]any
	}
	if err := json.Unmarshal(raw, &cases); err != nil {
		t.Fatal(err)
	}
	for _, c := range cases {
		out, err := Render(context.Background(), c.Path, c.Data)
		if len(c.Name) > 3 && c.Name[:3] == "NEG" {
			if err == nil {
				t.Errorf("PATHCHECK FAIL %s: expected a refusal, got %s", c.Name, out)
			} else {
				t.Logf("PATHCHECK ok (refused as expected) %s: %v", c.Name, err)
			}
			continue
		}
		if err != nil {
			t.Errorf("PATHCHECK FAIL %s: %v", c.Name, err)
			continue
		}
		t.Logf("PATHCHECK ok %s -> %s", c.Name, out)
	}
}
