require 'spec_helper'

# M8 step 1 addition (rule R7, ruled 2026-12-14 and revised the same day): what
# counts as a JWT-like token for the M3 rule "secrets never leave the process".
#
# The shared vectors live in docs/design/probes/m8/jwt-vectors.json; this copy
# under spec/vectors/ is byte for byte the same file (the leader checks with cmp).
# The input of a vector is the concatenation of its parts; a part
# {"repeat": [unit, times]} repeats +unit+ +times+ times.
#
# A token starts with eyJ, goes on with at least 4 base64url characters and is
# followed by two or more dot-separated segments; every further dot-separated
# segment belongs to the token; a segment after the first may be empty (an
# encrypted token whose key is not in it); it is not immediately next to a letter,
# digit or underscore on either side; the whole token is masked, never a part.
#
# Assertions, per R7:
# - redacted: false  -> the output equals the input;
# - redacted: true   -> the output changed, and no dot-separated segment of 6 or
#   more characters of any string in `tokens` (a string, or parts to join) appears
#   in the output. "The output changed" alone would let a three-segment match pass.
RSpec.describe 'M8: JWT-like tokens are redacted (shared vectors, R7)' do
  vectors_path = File.expand_path('vectors/jwt-vectors.json', __dir__)

  def build_input(parts)
    parts.map do |part|
      if part.is_a?(Hash) && part.key?('repeat')
        unit, times = part['repeat']
        unit * times
      else
        part.to_s
      end
    end.join
  end

  def token_text(entry)
    entry.is_a?(Array) ? build_input(entry) : entry.to_s
  end

  def surviving_segments(out, tokens)
    tokens.flat_map { |entry| token_text(entry).split('.') }
          .select { |segment| segment.length >= 6 && out.include?(segment) }
  end

  vectors = JSON.parse(File.read(vectors_path)).fetch('vectors')

  it 'loads the 17 shared vectors' do
    expect(vectors.size).to eq(17)
    expect(vectors.map { |v| v['name'] }).to include(
      'encrypted_token_empty_key_segment', 'token_followed_by_a_dotted_word',
      'token_before_an_ellipsis', 'short_third_segment', 'first_segment_too_short'
    )
  end

  vectors.each do |vector|
    name = vector.fetch('name')
    expected = vector.fetch('redacted')

    it "#{name}: sanitize #{expected ? 'masks every token segment' : 'leaves the input unchanged'} (redacted: #{expected})" do
      input = build_input(vector.fetch('parts'))
      out = DebugAgent::Sanitizer.sanitize(input)

      if expected
        expect(out).not_to eq(input), -> { "sanitize left the input unchanged\n  in: #{input[0, 120].inspect}" }
        leaked = surviving_segments(out, vector.fetch('tokens'))
        expect(leaked).to be_empty, -> { "segments of 6+ characters survived in the output: #{leaked.map { |s| s[0, 40] }.inspect}\n  out: #{out[0, 160].inspect}" }
        expect(out).to include(DebugAgent::Sanitizer::REDACTED)
      else
        expect(out).to eq(input)
      end
    end
  end
end
