Spinoff.migration(2) do |schema|
  schema.create_table(:workshops) do |t|
    t.primary_key :id
    t.string :title, null: false
    t.integer :seats, null: false
  end
  schema.create_table(:bookings) do |t|
    t.primary_key :id
    t.integer :workshop_id, null: false
    t.string :guest, null: false
  end
  schema.add_index(:bookings, [:workshop_id, :guest], unique: true)
  schema.create_table(:confirmations) do |t|
    t.primary_key :id
    t.integer :booking_id, null: false
    t.string :code, null: false
  end
end
