package main

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net/http"
	"net/url"
	"os"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/lib/pq"
)

// --- Domain ---

type Question struct {
	ID        int    `json:"id"`
	Author    string `json:"author"`
	Text      string `json:"text"`
	Answered  bool   `json:"answered"`
	CreatedAt string `json:"created_at"`
}

var ErrNotFound = errors.New("not found")

// --- Store interface ---

type Store interface {
	List() ([]Question, error)
	Create(author, text string) (Question, error)
	ToggleAnswered(id int) (Question, error)
	// Ready returns an error while the store can't serve requests.
	Ready() error
}

// --- In-memory store ---

type MemoryStore struct {
	mu        sync.RWMutex
	questions []Question
	nextID    int
}

func NewMemoryStore() *MemoryStore {
	return &MemoryStore{nextID: 1}
}

func (s *MemoryStore) List() ([]Question, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()

	out := make([]Question, len(s.questions))
	copy(out, s.questions)
	sort.Slice(out, func(i, j int) bool {
		return out[i].CreatedAt > out[j].CreatedAt
	})
	return out, nil
}

func (s *MemoryStore) Create(author, text string) (Question, error) {
	s.mu.Lock()
	defer s.mu.Unlock()

	q := Question{
		ID:        s.nextID,
		Author:    author,
		Text:      text,
		Answered:  false,
		CreatedAt: time.Now().UTC().Format(time.RFC3339),
	}
	s.nextID++
	s.questions = append(s.questions, q)
	return q, nil
}

func (s *MemoryStore) ToggleAnswered(id int) (Question, error) {
	s.mu.Lock()
	defer s.mu.Unlock()

	for i := range s.questions {
		if s.questions[i].ID == id {
			s.questions[i].Answered = !s.questions[i].Answered
			return s.questions[i], nil
		}
	}
	return Question{}, ErrNotFound
}

func (s *MemoryStore) Ready() error {
	return nil
}

// --- PostgreSQL store ---

// In a dev environment, the backend and Postgres start from zero at the
// same time, and Postgres usually takes longer. So the backend doesn't
// wait for it before serving HTTP: connect retries in the background, and
// the store reports itself not ready until the table exists.
type PGStore struct {
	db        *sql.DB
	connected atomic.Bool
}

func NewPGStore(databaseURL string) (*PGStore, error) {
	// Through a Connector, unlike sql.Open, each query's deadline also
	// applies to opening the connection.
	connector, err := pq.NewConnector(databaseURL)
	if err != nil {
		// A URL parse error quotes the whole URL, password included. Keep
		// only the reason, so the password stays out of the logs.
		var urlErr *url.Error
		if errors.As(err, &urlErr) {
			err = urlErr.Err
		}
		return nil, fmt.Errorf("parse DATABASE_URL: %w", err)
	}
	return &PGStore{db: sql.OpenDB(connector)}, nil
}

// connect retries until Postgres accepts connections and the table
// exists. Exiting instead would make Kubernetes restart the container with
// a growing delay, which can add tens of seconds to a cold start.
func (s *PGStore) connect() {
	for {
		err := s.migrate()
		if err == nil {
			break
		}
		log.Printf("Waiting for PostgreSQL: %v", err)
		time.Sleep(time.Second)
	}
	s.connected.Store(true)
	log.Println("Connected to PostgreSQL")
}

func (s *PGStore) migrate() error {
	// Without a deadline, a connection to an address that doesn't answer
	// waits for the operating system's TCP timeout, which takes minutes.
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	query := `CREATE TABLE IF NOT EXISTS questions (
		id SERIAL PRIMARY KEY,
		author VARCHAR(100) NOT NULL,
		text TEXT NOT NULL,
		answered BOOLEAN DEFAULT FALSE,
		created_at TIMESTAMP DEFAULT NOW()
	);`
	if _, err := s.db.ExecContext(ctx, query); err != nil {
		return fmt.Errorf("migrate: %w", err)
	}
	log.Println("Migration completed")
	return nil
}

func (s *PGStore) List() ([]Question, error) {
	rows, err := s.db.Query("SELECT id, author, text, answered, created_at FROM questions ORDER BY created_at DESC")
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	questions := []Question{}
	for rows.Next() {
		var q Question
		if err := rows.Scan(&q.ID, &q.Author, &q.Text, &q.Answered, &q.CreatedAt); err != nil {
			return nil, err
		}
		questions = append(questions, q)
	}
	return questions, nil
}

func (s *PGStore) Create(author, text string) (Question, error) {
	var q Question
	err := s.db.QueryRow(
		"INSERT INTO questions (author, text) VALUES ($1, $2) RETURNING id, author, text, answered, created_at",
		author, text,
	).Scan(&q.ID, &q.Author, &q.Text, &q.Answered, &q.CreatedAt)
	return q, err
}

func (s *PGStore) ToggleAnswered(id int) (Question, error) {
	var q Question
	err := s.db.QueryRow(
		"UPDATE questions SET answered = NOT answered WHERE id = $1 RETURNING id, author, text, answered, created_at",
		id,
	).Scan(&q.ID, &q.Author, &q.Text, &q.Answered, &q.CreatedAt)
	if err == sql.ErrNoRows {
		return q, ErrNotFound
	}
	return q, err
}

// Ready checks the connection every time, so the backend also becomes not
// ready if Postgres stops after the first connection.
func (s *PGStore) Ready() error {
	if !s.connected.Load() {
		return errors.New("not connected to PostgreSQL yet")
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	return s.db.PingContext(ctx)
}

// --- HTTP handlers ---

var store Store
var storageMode string
var appEnv string
var imageTag string

func main() {
	port := os.Getenv("PORT")
	if port == "" {
		port = "8080"
	}

	appEnv = os.Getenv("APP_ENV")
	if appEnv == "" {
		appEnv = "local"
	}
	imageTag = os.Getenv("IMAGE_TAG")
	if imageTag == "" {
		imageTag = "dev"
	}

	dbURL := os.Getenv("DATABASE_URL")
	if dbURL == "" {
		store = NewMemoryStore()
		storageMode = "memory"
		log.Println("No DATABASE_URL set — using in-memory store")
	} else {
		pg, err := NewPGStore(dbURL)
		if err != nil {
			log.Fatalf("Failed to initialize PostgreSQL store: %v", err)
		}
		store = pg
		storageMode = "postgresql"
		go pg.connect()
	}

	mux := http.NewServeMux()
	mux.HandleFunc("/api/questions", handleQuestions)
	mux.HandleFunc("/api/questions/", handleQuestion)
	mux.HandleFunc("/api/info", handleInfo)
	mux.HandleFunc("/api/health", handleHealth)
	mux.HandleFunc("/api/ready", handleReady)

	log.Printf("Server starting on port %s", port)
	log.Fatal(http.ListenAndServe(":"+port, mux))
}

func handleQuestions(w http.ResponseWriter, r *http.Request) {
	switch r.Method {
	case http.MethodGet:
		listQuestions(w, r)
	case http.MethodPost:
		createQuestion(w, r)
	default:
		http.Error(w, "Method not allowed", http.StatusMethodNotAllowed)
	}
}

func handleQuestion(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPatch {
		http.Error(w, "Method not allowed", http.StatusMethodNotAllowed)
		return
	}

	path := strings.TrimPrefix(r.URL.Path, "/api/questions/")
	id, err := strconv.Atoi(path)
	if err != nil {
		http.Error(w, "Invalid question ID", http.StatusBadRequest)
		return
	}

	toggleAnswered(w, r, id)
}

func listQuestions(w http.ResponseWriter, r *http.Request) {
	questions, err := store.List()
	if err != nil {
		http.Error(w, fmt.Sprintf("Failed to list questions: %v", err), http.StatusInternalServerError)
		return
	}

	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(questions)
}

func createQuestion(w http.ResponseWriter, r *http.Request) {
	var input struct {
		Author string `json:"author"`
		Text   string `json:"text"`
	}

	if err := json.NewDecoder(r.Body).Decode(&input); err != nil {
		http.Error(w, "Invalid request body", http.StatusBadRequest)
		return
	}

	if input.Author == "" || input.Text == "" {
		http.Error(w, "Author and text are required", http.StatusBadRequest)
		return
	}

	q, err := store.Create(input.Author, input.Text)
	if err != nil {
		http.Error(w, fmt.Sprintf("Failed to create question: %v", err), http.StatusInternalServerError)
		return
	}

	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(http.StatusCreated)
	json.NewEncoder(w).Encode(q)
}

func toggleAnswered(w http.ResponseWriter, r *http.Request, id int) {
	q, err := store.ToggleAnswered(id)
	if errors.Is(err, ErrNotFound) {
		http.Error(w, "Question not found", http.StatusNotFound)
		return
	}
	if err != nil {
		http.Error(w, fmt.Sprintf("Failed to update question: %v", err), http.StatusInternalServerError)
		return
	}

	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(q)
}

func handleInfo(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]string{
		"storage":   storageMode,
		"env":       appEnv,
		"image_tag": imageTag,
	})
}

// handleHealth answers as long as the process runs, for the liveness
// probe. It doesn't check the database: restarting the backend wouldn't
// bring Postgres up any sooner.
func handleHealth(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "application/json")
	w.Write([]byte(`{"status":"ok"}`))
}

// handleReady answers 200 only while the store can serve questions, for
// the readiness probe: Kubernetes sends no traffic to the backend before
// that.
func handleReady(w http.ResponseWriter, r *http.Request) {
	if err := store.Ready(); err != nil {
		http.Error(w, "Storage not ready", http.StatusServiceUnavailable)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	w.Write([]byte(`{"status":"ready"}`))
}
