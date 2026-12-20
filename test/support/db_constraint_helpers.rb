# frozen_string_literal: true

# Shared helpers for tests that exercise database constraints directly.
module DbConstraintHelpers
  # Runs a statement expected to fail at the database inside a savepoint so the
  # surrounding test transaction stays usable.
  def assert_db_rejects(&block)
    assert_raises(ActiveRecord::StatementInvalid) do
      ActiveRecord::Base.transaction(requires_new: true, &block)
    end
  end

  def assert_db_rejects_update(record, attrs)
    error = assert_raises(ActiveRecord::StatementInvalid) do
      record.class.transaction(requires_new: true) do
        record.update_columns(attrs)
      end
    end
    message = error.cause&.message || error.message
    assert(
      message.match?(/check constraint|foreign key|violates/i),
      "expected CHECK or FK violation, got: #{message}"
    )
  end

  # update/save returns false or raises; either way the row must be unchanged.
  def refused?
    result = yield
    result == false
  rescue ActiveRecord::ActiveRecordError, ActiveModel::ValidationError
    true
  end

  def check_constraint_exists?(table, name)
    sql = <<~SQL.squish
      SELECT 1
      FROM pg_constraint c
      INNER JOIN pg_class t ON c.conrelid = t.oid
      WHERE t.relname = #{ActiveRecord::Base.connection.quote(table)}
        AND c.conname = #{ActiveRecord::Base.connection.quote(name)}
        AND c.contype = 'c'
      LIMIT 1
    SQL
    ActiveRecord::Base.connection.select_value(sql).present?
  end

  def capture_sql
    statements = []
    callback = lambda do |_name, _start, _finish, _id, payload|
      sql = payload[:sql]
      statements << sql if sql
    end

    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      yield
    end

    statements
  end
end
