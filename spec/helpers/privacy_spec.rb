# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/privatecore/helpers/redactor'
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
  describe '#autofix_log' do
    it 'uses structured handle_exception with safe details' do
      allow(host).to receive(:handle_exception).and_call_original
      error = StandardError.new('contact alice@example.com')
      error.set_backtrace(['/home/alice@example.com/runner.rb:42:in `run`'])

      host.send(:autofix_log, error: error, context: 'boundary')

      expect(host).to have_received(:handle_exception) do |safe_error, **options|
        expect(safe_error.message).not_to include('alice@example.com')
        expect(safe_error.backtrace).to eq(['[path withheld]:42'])
        expect(options).to include(level: :warn, operation: 'boundary')
      end
    end
  end

  describe 'authorization' do
    let(:settings) { { enabled: true, org: 'LegionIO', repositories: ['lex-foo'] } }

    before do
      settings_ref = settings
      stub_const('Legion::Settings', Module.new do
        define_singleton_method(:dig) do |*keys|
          {
            %i[autofix enabled]             => settings_ref[:enabled],
            %i[autofix github org]          => settings_ref[:org],
            %i[autofix github repositories] => settings_ref[:repositories]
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
    it 'denies public test execution when disabled' do
      host = Object.new.extend(Legion::Extensions::Autofix::Runners::Fix)
      allow(host).to receive(:system)

      expect { host.run_tests(checkout_path: '/tmp/checkout') }
        .to raise_error(Legion::Extensions::Autofix::Helpers::Privacy::Blocked)
      expect(host).not_to have_received(:system)
    end
  end
end
