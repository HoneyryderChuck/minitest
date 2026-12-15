# frozen_string_literal: true

require_relative "../minitest"
require_relative "spec"
require_relative "ractor" if ENV["MT_RACTOR"]
require_relative "hell" if ENV["MT_HELL"]

Minitest.autorun
