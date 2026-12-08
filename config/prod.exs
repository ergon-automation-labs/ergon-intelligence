import Config

# Nothing build-time: everything a release needs (NATS host/port, database, node
# name, cookie) is read at boot from the environment in runtime.exs, so one
# artifact can run on air and mini.
