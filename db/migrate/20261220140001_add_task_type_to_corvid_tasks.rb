# frozen_string_literal: true

# corvid#901: Community Health Representative work is recorded as a typed
# Corvid::Task. task_type is nullable: null means an untyped Task, which
# behaves as before. A value that is present must be one of the four CHR
# types; a blank or unknown value is rejected by the database as well as by
# the model.
class AddTaskTypeToCorvidTasks < ActiveRecord::Migration[8.1]
  TASK_TYPES = %w[home_visit transport outreach education].freeze

  def change
    add_column :corvid_tasks, :task_type, :string

    add_index :corvid_tasks, [ :tenant_identifier, :task_type ]

    add_check_constraint :corvid_tasks,
      "task_type IS NULL OR task_type IN (#{TASK_TYPES.map { |type| "'#{type}'" }.join(", ")})",
      name: "corvid_tasks_task_type_check"
  end
end
