CREATE TABLE accounts (
    login text PRIMARY KEY,
    password_hash text NOT NULL,
    envelope jsonb NOT NULL
);

CREATE TABLE sessions (
    token_hash bytea PRIMARY KEY,
    login text NOT NULL REFERENCES accounts(login) ON DELETE CASCADE,
    expires_at timestamptz NOT NULL
);
CREATE INDEX sessions_expiry_idx ON sessions(expires_at);

CREATE TABLE auth_attempts (
    bucket text NOT NULL,
    minute timestamptz NOT NULL,
    hits integer NOT NULL,
    PRIMARY KEY (bucket, minute)
);

CREATE TABLE objects (
    owner text NOT NULL REFERENCES accounts(login) ON DELETE CASCADE,
    id uuid NOT NULL,
    spec jsonb NOT NULL,
    reserved bigint NOT NULL,
    next_block integer NOT NULL DEFAULT 0,
    ready boolean NOT NULL DEFAULT false,
    touched_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (owner, id)
);

CREATE TABLE blocks (
    owner text NOT NULL,
    id uuid NOT NULL,
    part integer NOT NULL,
    ciphertext bytea NOT NULL,
    PRIMARY KEY (owner, id, part),
    FOREIGN KEY (owner, id) REFERENCES objects(owner, id) ON DELETE CASCADE
);
