require 'spec_helper'

# M8 step 1 addition (ruled 2026-12-14): what counts as a JWT-like token for the
# M3 redaction rule "secrets never leave the process".
#
# The shared vectors live in docs/design/probes/m8/jwt-vectors.json; this copy
# under spec/vectors/ is byte for byte the same file (the leader checks with cmp).
# The input of a vector is the concatenation of its parts; a part
# {"repeat": [unit, times]} repeats +unit+ +times+ times. The redaction entry the
# engine calls must change the input exactly when the vector says `redacted` is
# true: a token that starts with eyJ, has three or more base64url segments
# separated by dots (each at least 4 characters) and is not immediately next to a
# letter, digit or underscore on either side (hyphens and dots do not count). The
# second segment need not start with eyJ: the key, IV and ciphertext of an
# encrypted (JWE) token do not, and a payload starting with a space encodes to eyI.
RSpec.describe 'M8: JWT-like tokens are redacted (shared vectors)' do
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

  vectors = JSON.parse(File.read(vectors_path)).fetch('vectors')

  it 'loads the shared vectors file' do
    expect(vectors.size).to eq(12)
    expect(vectors.map { |v| v['name'] }).to include('encrypted_token_five_segments', 'token_after_a_hyphen')
  end

  vectors.each do |vector|
    name = vector.fetch('name')
    expected = vector.fetch('redacted')

    it "#{name}: sanitize(#{expected ? 'changes' : 'leaves'}) the input (redacted: #{expected})" do
      input = build_input(vector.fetch('parts'))
      out = DebugAgent::Sanitizer.sanitize(input)

      changed = !out.equal?(input) && out != input
      expect(changed).to eq(expected), -> { "sanitize #{changed ? 'changed' : 'left'} the input; redacted: #{expected}\n  in:  #{input[0, 120].inspect}\n  out: #{out[0, 120].inspect}" }
      if expected
        expect(out).to include(DebugAgent::Sanitizer::REDACTED)
        # The whole token never survives; whatever is around it does.
        token = input[/eyJ[A-Za-z0-9_-]{4,}\.[A-Za-z0-9_-]{4,}\.[A-Za-z0-9_-]{4,}/]
        expect(out).not_to include(token) if token
      else
        expect(out).to eq(input)
      end
    end
  end
end
