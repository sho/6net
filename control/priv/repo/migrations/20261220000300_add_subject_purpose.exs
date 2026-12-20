defmodule Sixnet.Repo.Migrations.AddSubjectPurpose do
  use Ecto.Migration

  # What a computer is dedicated to. Null is an ordinary computer, which is
  # what every one made before this is.
  def change do
    alter table(:subjects) do
      add :purpose, :string
    end

    create constraint(:subjects, :subjects_purpose, check: "purpose IS NULL OR kind = 'computer'")
  end
end
