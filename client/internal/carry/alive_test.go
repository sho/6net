package carry

import (
	"testing"
	"time"
)

// The figures the README gives.
func TestAnEndThatIsGoneIsFoundInAboutFiveMinutes(t *testing.T) {
	if want := (Asking{Idle: 40 * time.Second, Spread: 20 * time.Second, Interval: 20 * time.Second, Count: 12}); Alive != want {
		t.Errorf("an end is asked %+v, want %+v", Alive, want)
	}
	soonest := Alive.Idle + time.Duration(Alive.Count)*Alive.Interval
	if latest := soonest + Alive.Spread; soonest != 280*time.Second || latest != 300*time.Second {
		t.Errorf("an end that is gone is found in %s to %s, want 280 to 300 seconds", soonest, latest)
	}
	// From the first question to the last, all of which have to be missed.
	if rides := time.Duration(Alive.Count-1) * Alive.Interval; rides <= 2*time.Minute {
		t.Errorf("an end that is there is lost to a path that loses everything for %s, want more than two minutes", rides)
	}
}
