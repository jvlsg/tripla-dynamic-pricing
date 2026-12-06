class ChangeCalculationsRateToBigint < ActiveRecord::Migration[7.1]
  def up
    if connection.adapter_name == "PostgreSQL"
      change_column :calculations, :rate, :bigint, null: false, using: "rate::bigint"
    else
      change_column :calculations, :rate, :bigint, null: false
    end
  end

  def down
    change_column :calculations, :rate, :string, null: false
  end
end
