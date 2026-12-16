# frozen_string_literal: true

require 'legion/settings'

module Legion
  module Extensions
    module Autofix
      module Settings
        def self.default
          {
            enabled:      false,
            batch:        { window_seconds: 300, count_threshold: 3 },
            llm:          { max_retries: 3 },
            github:       { token: nil, org: nil, repositories: [] },
            checkout_dir: '~/.legionio/autofix/'
          }
        end
      end
    end
  end
end

# Preserve the existing top-level configuration; extension defaults use a different namespace.
Legion::Settings.merge_settings(:autofix, Legion::Extensions::Autofix::Settings.default)
