# A deployment can refuse public networks of its own, such as hosts whose firewalls admit its app servers.
denied_networks = ENV["SURFGUARD_DENIED_NETWORKS"]&.split
raise "SURFGUARD_DENIED_NETWORKS is set but names no networks" if denied_networks&.empty?

Rails.application.config.x.outbound_policy = Surfguard::Policy.default.deny(*denied_networks)
