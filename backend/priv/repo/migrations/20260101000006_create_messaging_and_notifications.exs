defmodule Backend.Repo.Migrations.CreateMessagingAndNotifications do
  use Ecto.Migration

  def change do
    create table(:conversations, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :workspace_id, references(:workspaces, type: :uuid, on_delete: :delete_all), null: false
      add :kind, :text, null: false
      add :parent_type, :text, null: false
      add :parent_id, :uuid, null: false
      add :parent_conversation_id, references(:conversations, type: :uuid, on_delete: :nilify_all)
      add :created_by, :uuid
      add :inserted_at, :utc_datetime_usec, null: false
      add :updated_at, :utc_datetime_usec, null: false
      add :parent_message_id, :uuid

      add :space_id,
          references(:permission_spaces,
            type: :uuid,
            on_delete: :restrict,
            name: :conversations_team_id_fkey
          ),
          null: false

      add :permission_mode, :text, null: false, default: "inherit"
    end

    create index(:conversations, [:parent_conversation_id])

    create index(:conversations, [:parent_message_id])

    create unique_index(:conversations, [:parent_id],
             name: :conversations_unique_message_thread_parent_idx,
             where: "(kind = 'message_thread'::text) AND (parent_type = 'message'::text)"
           )

    create index(:conversations, [:workspace_id, :kind])

    create index(:conversations, [:workspace_id, :space_id])

    execute "ALTER TABLE conversations ADD CONSTRAINT conversations_created_by_fkey FOREIGN KEY (created_by, workspace_id) REFERENCES workspace_users(id, workspace_id) ON DELETE RESTRICT",
            "ALTER TABLE conversations DROP CONSTRAINT conversations_created_by_fkey"

    execute "ALTER TABLE conversations ADD CONSTRAINT conversations_space_workspace_fkey FOREIGN KEY (space_id, workspace_id) REFERENCES permission_spaces(id, workspace_id) ON DELETE RESTRICT",
            "ALTER TABLE conversations DROP CONSTRAINT conversations_space_workspace_fkey"

    create constraint(:conversations, :conversations_kind_check,
             check: "(kind = ANY (ARRAY['channel'::text, 'message_thread'::text]))"
           )

    create constraint(:conversations, :conversations_parent_type_check,
             check: "(parent_type = ANY (ARRAY['workspace'::text, 'message'::text]))"
           )

    create constraint(:conversations, :conversations_permission_mode_check,
             check: "(permission_mode = ANY (ARRAY['inherit'::text, 'restricted'::text]))"
           )

    create table(:messages, primary_key: false) do
      add :id, :uuid, primary_key: true

      add :conversation_id, references(:conversations, type: :uuid, on_delete: :delete_all),
        null: false

      add :workspace_id, references(:workspaces, type: :uuid, on_delete: :delete_all), null: false
      add :author_id, :uuid, null: false
      add :body, :text, null: false
      add :body_format, :text, null: false, default: "plain"
      add :edited_at, :utc_datetime_usec
      add :deleted_at, :utc_datetime_usec
      add :inserted_at, :utc_datetime_usec, null: false
      add :updated_at, :utc_datetime_usec, null: false
      add :attachments, {:array, :map}, null: false, default: []
    end

    create index(:messages, [:author_id])

    create index(:messages, [:conversation_id, :inserted_at])

    create index(:messages, [:workspace_id, :inserted_at])

    execute "ALTER TABLE messages ADD CONSTRAINT messages_author_id_fkey FOREIGN KEY (author_id, workspace_id) REFERENCES workspace_users(id, workspace_id) ON DELETE RESTRICT",
            "ALTER TABLE messages DROP CONSTRAINT messages_author_id_fkey"

    create table(:conversation_read_states, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :workspace_id, references(:workspaces, type: :uuid, on_delete: :delete_all), null: false

      add :conversation_id, references(:conversations, type: :uuid, on_delete: :delete_all),
        null: false

      add :user_id, :uuid, null: false
      add :last_read_message_id, references(:messages, type: :uuid, on_delete: :nilify_all)
      add :last_read_at, :utc_datetime_usec
      add :inserted_at, :utc_datetime_usec, null: false
      add :updated_at, :utc_datetime_usec, null: false
    end

    create index(:conversation_read_states, [:user_id])

    create unique_index(:conversation_read_states, [:workspace_id, :conversation_id, :user_id],
             name: :conversation_read_states_workspace_id_conversation_id_user_id_i
           )

    execute "ALTER TABLE conversation_read_states ADD CONSTRAINT conversation_read_states_user_id_fkey FOREIGN KEY (user_id, workspace_id) REFERENCES workspace_users(id, workspace_id) ON DELETE RESTRICT",
            "ALTER TABLE conversation_read_states DROP CONSTRAINT conversation_read_states_user_id_fkey"

    create table(:message_mentions, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :message_id, references(:messages, type: :uuid, on_delete: :delete_all), null: false
      add :user_id, references(:workspace_users, type: :uuid, on_delete: :delete_all), null: false
      add :start, :integer, null: false
      add :length, :integer, null: false
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create unique_index(:message_mentions, [:message_id, :user_id, :start])

    create index(:message_mentions, [:user_id])

    create constraint(:message_mentions, :message_mentions_length_positive, check: "(length > 0)")

    create constraint(:message_mentions, :message_mentions_start_nonnegative,
             check: "(start >= 0)"
           )

    create table(:message_reactions, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :message_id, references(:messages, type: :uuid, on_delete: :delete_all), null: false
      add :user_id, references(:workspace_users, type: :uuid, on_delete: :delete_all), null: false
      add :emoji, :text
      add :custom_emoji_id, references(:custom_emojis, type: :uuid, on_delete: :delete_all)
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create index(:message_reactions, [:custom_emoji_id])

    execute "CREATE UNIQUE INDEX message_reactions_once ON message_reactions USING btree (message_id, user_id, COALESCE(emoji, (custom_emoji_id)::text))",
            "DROP INDEX IF EXISTS message_reactions_once"

    create constraint(:message_reactions, :one_emoji,
             check: "((emoji IS NULL) <> (custom_emoji_id IS NULL))"
           )

    create table(:notifications, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :workspace_id, references(:workspaces, type: :uuid, on_delete: :delete_all), null: false

      add :recipient_id, references(:workspace_users, type: :uuid, on_delete: :delete_all),
        null: false

      add :actor_id, references(:workspace_users, type: :uuid, on_delete: :nilify_all)
      add :kind, :string, null: false
      add :resource_type, :string, null: false
      add :resource_id, :uuid, null: false
      add :target_url, :string, null: false
      add :title, :string, null: false
      add :body, :text, null: false, default: ""
      add :metadata, :map, null: false, default: %{}
      add :dedupe_key, :string
      add :read_at, :utc_datetime_usec
      add :archived_at, :utc_datetime_usec
      add :snoozed_until, :utc_datetime_usec
      add :pushed_at, :utc_datetime_usec
      add :inserted_at, :utc_datetime_usec, null: false
      add :updated_at, :utc_datetime_usec, null: false
    end

    create unique_index(:notifications, [:workspace_id, :recipient_id, :dedupe_key],
             name: :notifications_dedupe_idx,
             where: "dedupe_key IS NOT NULL"
           )

    create index(:notifications, [:workspace_id, :recipient_id, :snoozed_until],
             name: :notifications_snoozed_idx,
             where: "snoozed_until IS NOT NULL"
           )

    create index(:notifications, [:workspace_id, :recipient_id, :read_at],
             name: :notifications_unread_idx,
             where: "(read_at IS NULL) AND (archived_at IS NULL)"
           )

    create index(:notifications, [:workspace_id, :recipient_id, :archived_at, :inserted_at],
             name: :notifications_workspace_id_recipient_id_archived_at_inserted_at
           )

    create table(:notification_preferences, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :workspace_id, references(:workspaces, type: :uuid, on_delete: :delete_all), null: false
      add :user_id, references(:workspace_users, type: :uuid, on_delete: :delete_all), null: false
      add :push_mode, :string, null: false, default: "smart"
      add :quiet_hours_enabled, :boolean, null: false, default: false
      add :quiet_hours_start, :string, null: false, default: "22:00"
      add :quiet_hours_end, :string, null: false, default: "08:00"
      add :timezone, :string, null: false, default: "UTC"
      add :channels, :map, null: false, default: %{}
      add :inserted_at, :utc_datetime_usec, null: false
      add :updated_at, :utc_datetime_usec, null: false
    end

    create unique_index(:notification_preferences, [:workspace_id, :user_id])

    create table(:push_subscriptions, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :workspace_id, references(:workspaces, type: :uuid, on_delete: :delete_all), null: false
      add :user_id, references(:workspace_users, type: :uuid, on_delete: :delete_all), null: false
      add :session_id, references(:workspace_sessions, type: :uuid, on_delete: :delete_all)
      add :device_id, :string, null: false
      add :device_label, :string, null: false, default: ""
      add :platform, :string, null: false
      add :endpoint, :text
      add :p256dh, :string
      add :auth, :string
      add :token, :text
      add :token_hash, :string, null: false
      add :user_agent, :text
      add :last_seen_at, :utc_datetime_usec, null: false
      add :last_error, :text
      add :inserted_at, :utc_datetime_usec, null: false
      add :updated_at, :utc_datetime_usec, null: false
    end

    create index(:push_subscriptions, [:session_id])

    create index(:push_subscriptions, [:workspace_id, :user_id])

    create unique_index(:push_subscriptions, [:workspace_id, :user_id, :token_hash])

    create table(:push_vapid_keys, primary_key: false) do
      add :id, :string, primary_key: true
      add :public_key, :string, null: false
      add :private_key, :string, null: false
      add :subject, :string, null: false
      add :inserted_at, :utc_datetime_usec, null: false
      add :updated_at, :utc_datetime_usec, null: false
    end

    create table(:date_reminders, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :workspace_id, references(:workspaces, type: :uuid, on_delete: :delete_all), null: false
      add :user_id, references(:workspace_users, type: :uuid, on_delete: :delete_all), null: false
      add :table_id, references(:blocks, type: :uuid, on_delete: :delete_all), null: false
      add :row_id, :uuid, null: false
      add :field_id, :uuid, null: false
      add :target_at, :utc_datetime_usec, null: false
      add :offset_minutes, :integer, null: false, default: 0
      add :fire_at, :utc_datetime_usec, null: false
      add :fired_at, :utc_datetime_usec
      add :cancelled_at, :utc_datetime_usec
      add :inserted_at, :utc_datetime_usec, null: false
      add :updated_at, :utc_datetime_usec, null: false
    end

    create index(:date_reminders, [:fire_at],
             name: :date_reminders_pending_fire_at_idx,
             where: "(fired_at IS NULL) AND (cancelled_at IS NULL)"
           )

    create unique_index(:date_reminders, [:workspace_id, :user_id, :table_id, :row_id, :field_id],
             name: :date_reminders_user_cell_idx
           )

    execute "ALTER TABLE conversations ADD CONSTRAINT conversations_parent_message_id_fkey FOREIGN KEY (parent_message_id) REFERENCES messages(id) ON DELETE SET NULL",
            "ALTER TABLE conversations DROP CONSTRAINT conversations_parent_message_id_fkey"
  end
end
