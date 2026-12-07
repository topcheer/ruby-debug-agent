# frozen_string_literal: true

# Bundler requires a gem by its name: with `gem 'debug-agent'` in a Gemfile it
# runs `require 'debug-agent'`. The library lives in debug_agent.rb, so without
# this file nothing is loaded and a Rails application fails to boot with
# `uninitialized constant ... DebugAgent (NameError)` when
# config/application.rb references DebugAgent::RackMiddleware.
require_relative 'debug_agent'
