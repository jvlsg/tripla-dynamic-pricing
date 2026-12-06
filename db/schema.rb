# This file is auto-generated from the current state of the database. Instead
# of editing this file, please use the migrations feature of Active Record to
# incrementally modify your database, and then regenerate this schema definition.
#
# This file is the source Rails uses to define your schema when running `bin/rails
# db:schema:load`. When creating a new database, `bin/rails db:schema:load` tends to
# be faster and is potentially less error prone than running all of your
# migrations from scratch. Old migrations may fail to apply correctly if those
# migrations use external dependencies or application code.
#
# It's strongly recommended that you check this file into your version control system.

ActiveRecord::Schema[7.1].define(version: 2026_12_06_100000) do
  # These are extensions that must be enabled in order to support this database
  enable_extension "plpgsql"

  create_table "calculations", force: :cascade do |t|
    t.bigint "combination_id", null: false
    t.bigint "rate", null: false
    t.datetime "calculated_at", null: false
    t.datetime "expires_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["combination_id", "calculated_at"], name: "index_calculations_on_combination_id_and_calculated_at"
  end

  create_table "combinations", force: :cascade do |t|
    t.string "hotel", null: false
    t.string "room", null: false
    t.string "period", null: false
    t.datetime "last_queried_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["hotel", "room", "period"], name: "index_combinations_on_hotel_and_room_and_period", unique: true
  end

  add_foreign_key "calculations", "combinations"
end
