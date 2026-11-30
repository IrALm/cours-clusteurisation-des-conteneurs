"""QuickPoll API.

Une petite API de sondage, sans framework : la bibliothèque standard pour le
serveur HTTP, psycopg pour parler à Postgres.

Routes :
  GET  /api/health   le processus est vivant (ne regarde pas la base)
  GET  /api/info     version, conteneur, nœud, état de la base
  GET  /api/poll     la question et le nombre de votes par option
  POST /api/vote     {"option": "swarm" | "kubernetes" | "nomad"}

Variables d'environnement :
  APP_VERSION       version affichée (fixée au build)
  BROKEN=1          /api/health répond 503 (la version 2.1 « broken » du TP4)
  WARMUP_SECONDS    attente avant d'ouvrir le port, défaut 3
  DRAIN_SECONDS     après SIGTERM, temps laissé aux requêtes en cours, défaut 5
  NODE_NAME         nom du nœud Swarm, passé par la stack
  DB_HOST, DB_NAME, DB_USER, DB_PASSWORD ou DB_PASSWORD_FILE
"""

import json
import os
import signal
import socket
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import psycopg

VERSION = os.environ.get("APP_VERSION", "dev")
BROKEN = os.environ.get("BROKEN", "0") == "1"
WARMUP = float(os.environ.get("WARMUP_SECONDS", "3"))
DRAIN = float(os.environ.get("DRAIN_SECONDS", "5"))
NODE = os.environ.get("NODE_NAME", "")
PORT = int(os.environ.get("PORT", "8000"))

QUESTION = "Quel orchestrateur pour la prod ?"
OPTIONS = {"swarm": "Docker Swarm", "kubernetes": "Kubernetes", "nomad": "Nomad"}

server = None
schema_ready = False
schema_lock = threading.Lock()


def log(msg):
    print(time.strftime("%H:%M:%S"), msg, flush=True)


def db_password():
    # Le fichier est relu à chaque connexion : pratique pour la rotation du TP7.
    path = os.environ.get("DB_PASSWORD_FILE")
    if path:
        with open(path) as f:
            return f.read().strip()
    return os.environ.get("DB_PASSWORD", "")


def connect():
    return psycopg.connect(
        host=os.environ.get("DB_HOST", "db"),
        dbname=os.environ.get("DB_NAME", "quickpoll"),
        user=os.environ.get("DB_USER", "quickpoll"),
        password=db_password(),
        connect_timeout=2,
        autocommit=True,
    )


def ensure_schema(conn):
    global schema_ready
    if schema_ready:
        return
    with schema_lock:
        if schema_ready:
            return
        try:
            conn.execute(
                "CREATE TABLE IF NOT EXISTS votes ("
                " id serial PRIMARY KEY,"
                " option text NOT NULL,"
                " created_at timestamptz NOT NULL DEFAULT now())"
            )
        except psycopg.errors.UniqueViolation:
            pass  # une autre réplique l'a créée au même moment
        schema_ready = True


def db_error(e):
    global schema_ready
    # Table supprimée (restauration --clean, nouvelle base...) : on la recréera.
    if isinstance(e, psycopg.errors.UndefinedTable):
        schema_ready = False
    log("db error: " + str(e).strip().splitlines()[0])


def db_state():
    try:
        with connect() as conn:
            conn.execute("SELECT 1")
        return "up"
    except psycopg.Error:
        return "down"


class Handler(BaseHTTPRequestHandler):
    server_version = "quickpoll"
    sys_version = ""

    def log_message(self, fmt, *args):
        if self.path != "/api/health":  # le healthcheck noierait les journaux
            log(fmt % args)

    def send_json(self, code, body):
        data = json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        if self.path == "/api/health":
            if BROKEN:
                self.send_json(503, {"status": "broken"})
            else:
                self.send_json(200, {"status": "ok"})
        elif self.path == "/api/info":
            self.send_json(200, {
                "version": VERSION,
                "hostname": socket.gethostname(),
                "node": NODE or "?",
                "db": db_state(),
            })
        elif self.path == "/api/poll":
            self.poll()
        else:
            self.send_json(404, {"error": "not found"})

    def do_POST(self):
        if self.path != "/api/vote":
            return self.send_json(404, {"error": "not found"})
        try:
            length = int(self.headers.get("Content-Length", 0))
            option = json.loads(self.rfile.read(length) or b"{}").get("option")
        except (ValueError, AttributeError):
            option = None
        if option not in OPTIONS:
            return self.send_json(400, {"error": "option inconnue"})
        try:
            with connect() as conn:
                ensure_schema(conn)
                conn.execute("INSERT INTO votes (option) VALUES (%s)", (option,))
        except psycopg.Error as e:
            db_error(e)
            return self.send_json(503, {"error": "base indisponible"})
        self.send_json(201, {"ok": True, "option": option})

    def poll(self):
        try:
            with connect() as conn:
                ensure_schema(conn)
                rows = conn.execute(
                    "SELECT option, count(*) FROM votes GROUP BY option"
                ).fetchall()
        except psycopg.Error as e:
            db_error(e)
            return self.send_json(503, {"error": "base indisponible"})
        counts = dict(rows)
        results = [
            {"id": key, "label": label, "votes": counts.get(key, 0)}
            for key, label in OPTIONS.items()
        ]
        self.send_json(200, {
            "question": QUESTION,
            "results": results,
            "total": sum(counts.values()),
        })


def on_sigterm(signum, frame):
    if server is None:  # arrêté pendant le warmup : rien à vider
        sys.exit(0)
    log(f"SIGTERM, on finit les requêtes en cours pendant {DRAIN:g}s")

    def stop():
        time.sleep(DRAIN)
        server.shutdown()

    threading.Thread(target=stop, daemon=True).start()


def main():
    global server
    signal.signal(signal.SIGTERM, on_sigterm)
    signal.signal(signal.SIGINT, on_sigterm)
    log(f"QuickPoll API {VERSION}{' (BROKEN)' if BROKEN else ''}, démarrage dans {WARMUP:g}s")
    time.sleep(WARMUP)  # la « configuration » qui se charge
    server = ThreadingHTTPServer(("0.0.0.0", PORT), Handler)
    server.daemon_threads = False  # server_close() attend les requêtes en cours
    log(f"prête, écoute sur :{PORT}")
    server.serve_forever()
    server.server_close()
    log("arrêtée")


if __name__ == "__main__":
    main()
