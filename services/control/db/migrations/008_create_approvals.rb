# frozen_string_literal: true

# Phone approvals (docs/AUTH.md "Approvals"): a computer asks for one
# operation, the owner approves it in Connect, and the computer's own token
# (only its SHA-256 is stored) works for that operation until it expires.
Sequel.migration do
  up do
    create_table(:approvals) do
      String :id, primary_key: true
      String :token_sha256, null: false, unique: true
      String :client, null: false
      String :client_addr, null: false
      String :scope, null: false
      String :state, null: false
      # The computer does not know the device yet: Connect hands it the CA
      # pin (docs/AUTH.md "Approvals", first contact).
      TrueClass :first_contact, null: false, default: false
      # Maintenance scopes: the code Connect sent with its approval, used
      # once to open the window.
      String :code
      Integer :created_at_unix, null: false
      Integer :expires_at_unix, null: false
    end
  end

  down do
    drop_table(:approvals)
  end
end
