# frozen_string_literal: true

require 'spec_helper'
require 'tempfile'
require 'legion/extensions/autofix/client'

RSpec.describe Legion::Extensions::Autofix::Settings do
  real_settings = Legion::Settings

  before do
    stub_const('Legion::Settings', real_settings)
    @original_loader = Legion::Settings.loader
    Legion::Settings.loader = Legion::Settings::Loader.new
  end

  after { Legion::Settings.loader = @original_loader }

  it 'keeps an unconfigured standalone client disabled with registered top-level defaults' do
    Legion::Settings.merge_settings(:autofix, described_class.default)
    client = Legion::Extensions::Autofix::Client.new

    result = client.batch_triage(events: [{ lex: 'lex-foo', message: 'private event' }])

    expect(Legion::Settings[:autofix][:enabled]).to be(false)
    expect(result[:success]).to be(false)
    expect(result[:reason]).to eq('autofix is disabled')
  end

  it 'preserves explicit user policy when defaults are registered after configuration' do
    Tempfile.create(['autofix-policy', '.json']) do |file|
      file.write(Legion::JSON.dump({ autofix: { enabled: true, github: { org: 'ExampleOrg', repositories: ['lex-foo'] } } }))
      file.flush
      Legion::Settings.loader.load_file(file.path)
      Legion::Settings.merge_settings(:autofix, described_class.default)

      expect(Legion::Settings[:autofix]).to include(enabled: true)
      expect(Legion::Settings[:autofix][:github]).to include(org: 'ExampleOrg', repositories: ['lex-foo'])
      expect(Legion::Settings[:autofix][:batch]).to include(window_seconds: 300, count_threshold: 3)
    end
  end
end
