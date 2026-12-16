# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/autofix/helpers/privacy'
require 'legion/extensions/autofix/runners/triage'
require 'legion/extensions/autofix/runners/pipeline'

RSpec.describe Legion::Extensions::Autofix::Helpers::Privacy do
  subject(:host) { Object.new.extend(described_class) }

  describe '#autofix_sanitize' do
    it 'redacts nested sensitive values locally without metadata' do
      payload = {
        message: 'Contact alice@example.com or 555-123-4567',
        nested:  [{ ssn: '123-45-6789' }]
      }

      result = host.send(:autofix_sanitize, value: payload)

      expect(result[:message]).not_to include('alice@example.com', '555-123-4567')
      expect(result[:nested].first[:ssn]).not_to include('123-45-6789')
      expect(result).not_to have_key(:mapping)
      expect(result).not_to have_key(:detections)
    end

    it 'fails closed when the redactor fails' do
      allow(Legion::Extensions::Privatecore::Helpers::Redactor).to receive(:redact).and_raise(StandardError)

      expect { host.send(:autofix_sanitize, value: 'alice@example.com') }
        .to raise_error(Legion::Extensions::Autofix::Helpers::Privacy::Blocked)
    end
  end

  describe 'authorization' do
    let(:settings) { { enabled: true, org: 'LegionIO', repositories: ['lex-foo'] } }

    before do
      stub_const('Legion::Settings', Module.new do
        define_singleton_method(:dig) do |*keys|
          {
            %i[autofix enabled]             => settings[:enabled],
            %i[autofix github org]          => settings[:org],
            %i[autofix github repositories] => settings[:repositories]
          }[keys]
        end
      end)
    end

    it 'requires exact opt-in and destination configuration' do
      settings[:enabled] = false

      expect { host.send(:autofix_destination!, owner: 'LegionIO', repo: 'lex-foo') }
        .to raise_error(Legion::Extensions::Autofix::Helpers::Privacy::Blocked)

      settings[:enabled] = true
      settings[:org] = nil
      expect { host.send(:autofix_destination!, owner: 'LegionIO', repo: 'lex-foo') }
        .to raise_error(Legion::Extensions::Autofix::Helpers::Privacy::Blocked)
    end

    it 'denies repositories outside the exact allowlist' do
      expect { host.send(:autofix_destination!, owner: 'LegionIO', repo: 'lex-other') }
        .to raise_error(Legion::Extensions::Autofix::Helpers::Privacy::Blocked)
    end
  end

  describe 'direct routes' do
    before do
      stub_const('Legion::Settings', Module.new do
        def self.dig(*) = false
      end)
      stub_const('Legion::LLM', Module.new { def self.structured(**); end })
      allow(Legion::LLM).to receive(:structured)
    end

    it 'does not call the LLM for disabled direct triage' do
      result = Object.new.extend(Legion::Extensions::Autofix::Runners::Triage).batch_triage(events: [{ lex: 'lex-foo' }])

      expect(result[:success]).to be(false)
      expect(Legion::LLM).not_to have_received(:structured)
    end

    it 'does not flush or buffer disabled actor events' do
      buffer = instance_double(Legion::Extensions::Autofix::Helpers::BatchBuffer, add: nil, flush!: [])
      allow(Legion::Extensions::Autofix::Runners::Pipeline).to receive(:buffer).and_return(buffer)
      host = Object.new.extend(Legion::Extensions::Autofix::Runners::Pipeline)

      host.handle_log_event(lex: 'lex-foo')

      expect(buffer).not_to have_received(:add)
      expect(buffer).not_to have_received(:flush!)
    end
  end
end
