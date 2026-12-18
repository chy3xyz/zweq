CREATE TABLE IF NOT EXISTS hello_greet_log (
    id INTEGER PRIMARY KEY,
    message TEXT NOT NULL,
    created_at INTEGER NOT NULL DEFAULT 0
);
