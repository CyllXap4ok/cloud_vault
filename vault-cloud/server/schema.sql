-- Схема БД. Выполняется при старте API (идемпотентно) и при создании БД.
-- Сервер хранит только шифротекст: конверт ключа (envelope) он открыть не может.

CREATE TABLE IF NOT EXISTS accounts (
    login text PRIMARY KEY,
    email text,
    email_verified boolean NOT NULL DEFAULT false,
    password_hash text,
    envelope jsonb NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX IF NOT EXISTS accounts_email_key ON accounts (lower(email));

CREATE TABLE IF NOT EXISTS sessions (
    token_hash bytea PRIMARY KEY,
    refresh_hash bytea,
    login text NOT NULL REFERENCES accounts(login) ON DELETE CASCADE,
    expires_at timestamptz NOT NULL,
    refresh_expires_at timestamptz,
    created_at timestamptz NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX IF NOT EXISTS sessions_refresh_key ON sessions (refresh_hash);
CREATE INDEX IF NOT EXISTS sessions_expiry_idx ON sessions(expires_at);
CREATE INDEX IF NOT EXISTS sessions_refresh_expiry_idx ON sessions(refresh_expires_at);

CREATE TABLE IF NOT EXISTS auth_attempts (
    bucket text NOT NULL,
    minute timestamptz NOT NULL,
    hits integer NOT NULL,
    PRIMARY KEY (bucket, minute)
);

-- Одноразовый код подтверждения адреса почты.
CREATE TABLE IF NOT EXISTS email_codes (
    login text NOT NULL REFERENCES accounts(login) ON DELETE CASCADE,
    purpose text NOT NULL,
    code_hash bytea NOT NULL,
    attempts integer NOT NULL DEFAULT 0,
    created_at timestamptz NOT NULL DEFAULT now(),
    expires_at timestamptz NOT NULL,
    PRIMARY KEY (login, purpose)
);

-- Вход через внешних провайдеров (Google, Яндекс).
CREATE TABLE IF NOT EXISTS oauth_identities (
    provider text NOT NULL,
    subject text NOT NULL,
    login text NOT NULL REFERENCES accounts(login) ON DELETE CASCADE,
    created_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (provider, subject)
);
CREATE INDEX IF NOT EXISTS oauth_identities_login_idx ON oauth_identities(login);

-- Незавершённые входы через браузер: приложение опрашивает статус.
CREATE TABLE IF NOT EXISTS oauth_states (
    poll_hash bytea PRIMARY KEY,
    state text NOT NULL UNIQUE,
    provider text NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    expires_at timestamptz NOT NULL,
    delivery jsonb
);

CREATE TABLE IF NOT EXISTS objects (
    owner text NOT NULL REFERENCES accounts(login) ON DELETE CASCADE,
    id uuid NOT NULL,
    spec jsonb NOT NULL,
    reserved bigint NOT NULL,
    next_block integer NOT NULL DEFAULT 0,
    ready boolean NOT NULL DEFAULT false,
    touched_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (owner, id)
);
CREATE INDEX IF NOT EXISTS objects_catalog_idx ON objects(owner, touched_at DESC);

CREATE TABLE IF NOT EXISTS blocks (
    owner text NOT NULL,
    id uuid NOT NULL,
    part integer NOT NULL,
    ciphertext bytea NOT NULL,
    PRIMARY KEY (owner, id, part),
    FOREIGN KEY (owner, id) REFERENCES objects(owner, id) ON DELETE CASCADE
);
