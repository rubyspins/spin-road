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
  schema.add_index(:bookings, %i[workshop_id guest], unique: true)
end
