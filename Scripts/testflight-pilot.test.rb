# frozen_string_literal: true
require 'minitest/autorun'
require_relative 'testflight-pilot'

class PilotTest < Minitest::Test
  class FakeApple
    attr_accessor :internal, :assigned, :notes
    attr_reader :writes

    def initialize
      @internal = true
      @writes = []
    end

    def call(path, method: Net::HTTP::Get, data: nil)
      if data
        @writes << [path, method]
        if path.end_with?('/relationships/builds')
          @assigned = data.first.fetch(:id)
        else
          @notes = data.fetch(:attributes).fetch(:whatsNew)
        end
        return {}
      end
      case path
      when '/v1/apps/6840331887'
        { 'data' => { 'attributes' => { 'bundleId' => Pilot::BUNDLE } } }
      when '/v1/betaGroups/pilot'
        { 'data' => { 'attributes' => { 'name' => Pilot::NAME, 'isInternalGroup' => internal } } }
      when '/v1/betaGroups/pilot/app'
        { 'data' => { 'id' => Pilot::APP } }
      when '/v1/builds/apple/buildBetaDetail'
        { 'data' => { 'attributes' => { 'internalBuildState' => 'IN_BETA_TESTING' } } }
      else
        raise path
      end
    end

    def rows(path, query = {})
      return enum_for(:rows, path, query) unless block_given?
      if path == '/v1/betaGroups/pilot/builds'
        yield({ 'id' => assigned }, []) if assigned
      elsif path == '/v1/builds/apple/betaBuildLocalizations'
        yield({ 'id' => 'local', 'attributes' => { 'locale' => 'en-US', 'whatsNew' => notes } }, []) if notes
      else
        raise path
      end
    end
  end

  def setup
    @api = FakeApple.new
    @pilot = Pilot.new(@api, 'pilot')
    @build = { 'id' => 'apple', 'processing' => 'VALID', 'expired' => false }
  end

  def test_require_internal_target
    @api.internal = false
    assert_raises(RuntimeError) { @pilot.verify_target }
    assert_empty @api.writes
  end

  def test_reject_unprocessed_build
    assert_raises(RuntimeError) { @pilot.distribute(@build.merge('processing' => 'PROCESSING'), 'notes') }
    assert_empty @api.writes
  end

  def test_create_verify_and_retry_without_writes
    @pilot.verify_target
    2.times do
      result = @pilot.distribute(@build, 'notes')
      assert_equal Pilot::NAME, result['group']
      assert_equal 'IN_BETA_TESTING', result['internalBuildState']
      assert result['notesVerified']
    end
    assert_equal 2, @api.writes.size
    @pilot.distribute(@build, 'updated')
    assert_equal ['/v1/betaBuildLocalizations/local', Net::HTTP::Patch], @api.writes.last
    assert_equal 3, @api.writes.size
  end
end
