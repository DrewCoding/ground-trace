import logging
import os

SESSIONS_TABLE = os.environ["SESSIONS_TABLE"]
QUEUE_TABLE = os.environ["QUEUE_TABLE"]
PLAYERS_PER_MATCH = 2

# A ticket nobody has polled for this long is garbage. TTL deletes it
# eventually, but TTL makes no promptness guarantee, so poll_ticket checks the
# age itself rather than trusting the row's absence.
TICKET_TTL_SECONDS = 300

# A waiting ticket whose client has stopped polling - crashed, closed, lost
# its connection - is a ghost: matching it with a real player would launch a
# server for one person. Five missed polls at the client's 2s interval.
TICKET_STALE_SECONDS = 10

# A matched ticket is the record that an account is in a match, and nobody
# polls it once the player has connected. Kept well past any match length so
# TTL can't erase it mid-game and let the same account queue a second time.
MATCHED_TICKET_TTL_SECONDS = 24 * 60 * 60

# How long a matched account is assumed to be on its way to the server before
# the server's own player list has to vouch for it. Covers a Fargate cold
# start plus the connect; the client gives up on provisioning at 150s.
MATCH_JOIN_GRACE_SECONDS = 180

# How long a join token is good for. A fresh one is issued on every poll that
# reports the match, and the client connects straight away, so this only has
# to outlast one connection attempt.
JOIN_TOKEN_TTL_SECONDS = 60

# How long a session can go without reporting before we stop offering it.
# TTL on the table is only garbage collection and AWS makes no promptness
# guarantee, so liveness is decided here by age instead. Comfortably longer
# than SessionHeartbeat's 10s interval.
SESSION_STALE_SECONDS = 45

# Garbage-collection horizon for a session row, refreshed by each heartbeat.
# Normally irrelevant for Fargate: ecs_events deletes the row as soon as the
# task stops. For Agones it's what eventually removes rows nothing else does.
SESSION_EXPIRY_SECONDS = SESSION_STALE_SECONDS * 4

# A hard ceiling on how much this endpoint can ever cost. Unlike the shared
# secret, this holds even against someone who extracted the key from a game
# build - they can spam requests, but they cannot make us run more than this
# many Fargate tasks at once.
MAX_CONCURRENT_SESSIONS = int(os.environ.get("MAX_CONCURRENT_SESSIONS", "4"))

METRICS_NAMESPACE = os.environ.get("METRICS_NAMESPACE", "GroundTrace/Matchmaker")

# Which backend launches game servers: fargate or agones. See mm/backends.
# Defaults to fargate so ecs_events, which is never given it, labels its
# metrics correctly - it only ever hears about ECS tasks.
ORCHESTRATOR = os.environ.get("ORCHESTRATOR", "fargate")

log = logging.getLogger()
log.setLevel(logging.INFO)
