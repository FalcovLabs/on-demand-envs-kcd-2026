package main

import (
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net/http"
	"os"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	_ "github.com/lib/pq"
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
	Health() error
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

func (s *MemoryStore) Health() error {
	return nil
}

// --- PostgreSQL store ---

type PGStore struct {
	db *sql.DB
}

func NewPGStore(databaseURL string) (*PGStore, error) {
	db, err := sql.Open("postgres", databaseURL)
	if err != nil {
		return nil, fmt.Errorf("open db: %w", err)
	}
	if err := db.Ping(); err != nil {
		return nil, fmt.Errorf("ping db: %w", err)
	}

	query := `CREATE TABLE IF NOT EXISTS questions (
		id SERIAL PRIMARY KEY,
		author VARCHAR(100) NOT NULL,
		text TEXT NOT NULL,
		answered BOOLEAN DEFAULT FALSE,
		created_at TIMESTAMP DEFAULT NOW()
	);`
	if _, err := db.Exec(query); err != nil {
		return nil, fmt.Errorf("migrate: %w", err)
	}
	log.Println("Migration completed")

	return &PGStore{db: db}, nil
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

func (s *PGStore) Health() error {
	return s.db.Ping()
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
		log.Println("Connected to PostgreSQL")
	}

	mux := http.NewServeMux()
	mux.HandleFunc("/api/questions", handleQuestions)
	mux.HandleFunc("/api/questions/", handleQuestion)
	mux.HandleFunc("/api/info", handleInfo)
	mux.HandleFunc("/api/health", handleHealth)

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

func handleHealth(w http.ResponseWriter, r *http.Request) {
	if err := store.Health(); err != nil {
		http.Error(w, "Storage unhealthy", http.StatusServiceUnavailable)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	w.Write([]byte(`{"status":"ok"}`))
}
