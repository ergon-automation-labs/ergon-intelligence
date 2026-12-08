import Config

# No Repo, no PulsePublisher, no NATS consumer: the tests inject fakes
# (`:repo`, `:kv`) and must not need a broker or a database to pass. The flag is
# runtime so `Application`'s branches stay live code for dialyzer.
config :bot_army_intelligence, start_children: false
