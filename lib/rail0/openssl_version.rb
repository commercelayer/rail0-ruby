# frozen_string_literal: true

# Loaded before anything that needs OpenSSL.
#
# The optional `eth` gem (signing, SIWE) wants an older `openssl` than the one Ruby 4 ships
# as a default gem. Without Bundler the first `require "openssl"` takes the default one, and
# `eth` can then no longer be loaded in that process. When `eth` is installed, the version it
# wants is chosen first. Under Bundler the versions are already settled and this changes nothing.
begin
  gem "eth", "~> 0.5"
  wanted = Gem.loaded_specs["eth"]&.runtime_dependencies&.find { |dep| dep.name == "openssl" }
  gem "openssl", *wanted.requirement.as_list if wanted
rescue LoadError
  # `eth` is not installed, or `openssl` was already loaded: rail0/signing says which.
  nil
end

require "openssl"
