// Package board keeps a small task list: ordinary Go, written for the syntax corpus.
package board

import (
	"errors"
	"fmt"
	"strings"
	"sync"
)

const (
	MaxTasks = 1024
	Version  = "1.8.2"
	mask     = 0b1010_1010
)

var (
	ErrFull     = errors.New("board is full")
	defaultTag  = "web"
	sheetFactor = 3.5e-2
)

// Priority says how urgent a task is.
type Priority int

const (
	Low Priority = iota
	Normal
	High
)

func (p Priority) String() string {
	switch p {
	case Low:
		return "low"
	case High:
		return "high"
	default:
		return "normal"
	}
}

// Task is a unit of work, with JSON tags.
type Task struct {
	ID       uint64            `json:"id"`
	Title    string            `json:"title"`
	Priority Priority          `json:"priority"`
	Done     bool              `json:"done"`
	Labels   map[string]string `json:"labels,omitempty"`
}

type Store interface {
	Add(title string) (uint64, error)
	Open() int
}

type MemoryStore struct {
	mu    sync.Mutex
	tasks []*Task
	next  uint64
}

func NewMemoryStore() *MemoryStore {
	return &MemoryStore{tasks: make([]*Task, 0, 8), next: 1}
}

func (s *MemoryStore) Add(title string) (uint64, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if len(s.tasks) >= MaxTasks {
		return 0, ErrFull
	}
	id := s.next
	s.next++
	s.tasks = append(s.tasks, &Task{
		ID:       id,
		Title:    strings.TrimSpace(title),
		Priority: Normal,
		Labels:   map[string]string{"source": defaultTag},
	})
	return id, nil
}

func (s *MemoryStore) Open() int {
	s.mu.Lock()
	defer s.mu.Unlock()
	n := 0
	for _, t := range s.tasks {
		if !t.Done {
			n++
		}
	}
	return n
}

func parsePriority(text string) (Priority, bool) {
	switch strings.ToLower(text) {
	case "low":
		return Low, true
	case "high":
		return High, true
	default:
		return Normal, false
	}
}

/*
Block comments work too: a "quote" and a newline inside are no trouble.
*/

func main() {
	store := NewMemoryStore()
	done := make(chan uint64, 4)
	var wg sync.WaitGroup

	go func() {
		id, err := store.Add("write docs\twith \"quotes\"\n")
		if err != nil {
			fmt.Println("add failed:", err)
			return
		}
		done <- id
	}()

	wg.Add(1)
	go func() {
		defer wg.Done()
		p, ok := parsePriority("HIGH")
		fmt.Printf("priority %d %v ok=%v rune=%q\n", p, p, ok, 'x')
	}()
	wg.Wait()
	close(done)
	id := <-done
	fmt.Printf("added #%d\n", id)

	raw := `a raw string
with two lines`
	fmt.Println(raw, Version, mask, sheetFactor, 1i)

	total := 0
loop:
	for i := 0; i < 3; i++ {
		if i == 1 {
			continue loop
		}
		total += i << 2
	}
	fmt.Printf("%d of %d tasks open, float %.3f, hex %#x, oct %o\n", store.Open(), total, 2.5, 0xFF, 0755)
}
