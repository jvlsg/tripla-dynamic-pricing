class CreateCombinationsAndCalculations < ActiveRecord::Migration[7.1]
  def change
    create_table :combinations do |t|
      t.string :hotel, null: false
      t.string :room, null: false
      t.string :period, null: false
      t.datetime :last_queried_at

      t.timestamps
    end

    add_index :combinations, %i[hotel room period], unique: true

    create_table :calculations do |t|
      t.references :combination, null: false, foreign_key: true, index: false
      t.bigint :rate, null: false
      t.datetime :calculated_at, null: false
      t.datetime :expires_at, null: false

      t.timestamps
    end

    add_index :calculations, %i[combination_id calculated_at]
  end
end
