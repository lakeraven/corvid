# frozen_string_literal: true

require "digest"

# Builds synthetic IHS Standard Code Book delimited exports with real CRLF line endings.
module ScbTableFixtureHelper
  LOADED_AT = Time.utc(2001, 3, 17, 14, 30, 0).freeze

  TRIBE_HEADER = "Code,Tribe,Active Flag"

  TRIBE_VALID_ROWS = [
    TRIBE_HEADER,
    "901,Synthetic Tribe Alpha,Active",
    "902,Synthetic Tribe Beta,Active",
    "903,Synthetic Tribe Gamma,Active",
    "904,Synthetic Tribe Delta,Inactive"
  ].freeze

  module_function

  def write_scb_crlf(path, rows)
    payload = rows.join("\r\n") + "\r\n"
    File.binwrite(path, payload)
    payload
  end

  def sha256_hex(payload)
    Digest::SHA256.hexdigest(payload)
  end

  def tribe_valid_payload
    rows_to_payload(TRIBE_VALID_ROWS)
  end

  def rows_to_payload(rows)
    rows.join("\r\n") + "\r\n"
  end
end
