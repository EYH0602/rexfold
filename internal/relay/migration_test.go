package relay

import (
	"encoding/json"
	"testing"
)

func TestMigrationIgnoresUnprojectedSourceWindows(t *testing.T) {
	const session = "session:projection"
	bounds := []float64{0, 0, 1, 1}
	terminal := Window{ID: "window:terminal", Layers: []Layer{{ID: "layer:terminal", Kind: "tiled", Bounds: bounds,
		Layout: &Node{Rect: bounds, BlockID: "block:terminal"},
		Blocks: []Block{{ID: "block:terminal", Creator: terminalCreator, Flavor: shellFlavor}}}}}
	floating := Window{ID: "window:floating", Layers: []Layer{{ID: "layer:floating", Kind: "floating"}}}
	view, err := json.Marshal(View{Session: Session{ID: session}, Windows: []Window{floating, terminal}})
	if err != nil {
		t.Fatal(err)
	}
	projected, err := MigrationSourceView(view, session)
	if err != nil || len(projected.Windows) != 1 || projected.Windows[0].ID != terminal.ID {
		t.Fatalf("upstream projection lost its supported terminal window: %+v (%v)", projected, err)
	}
	if _, err := MigrationView(view, session); err == nil {
		t.Fatal("captured project accepted a window the replacement would drop")
	}
}
