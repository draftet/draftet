defmodule Backend.Permissions.Capabilities do
  @moduledoc false

  import Bitwise

  @capabilities [
    :view,
    :comment,
    :post,
    :create_child,
    :edit_content,
    :delete_content,
    :edit_own_message,
    :delete_own_message,
    :manage_messages,
    :manage_resource,
    :manage_resource_permissions,
    :create_resource,
    :manage_space,
    :manage_space_members,
    :manage_space_roles,
    :invite_members,
    :manage_groups,
    :manage_roles,
    :manage_apps,
    :manage_workspace,
    :recover_content,
    :share_resource,
    :browse_member_directory
  ]

  @bits @capabilities
        |> Enum.with_index()
        |> Map.new(fn {capability, index} -> {capability, 1 <<< index} end)

  @content_capabilities [
    :view,
    :comment,
    :post,
    :create_child,
    :edit_content,
    :delete_content,
    :edit_own_message,
    :delete_own_message,
    :manage_messages,
    :manage_resource,
    :create_resource,
    :share_resource
  ]
  @owner_capabilities [
    :manage_resource_permissions,
    :manage_space,
    :manage_space_members,
    :manage_space_roles,
    :invite_members,
    :manage_groups,
    :manage_roles,
    :manage_apps,
    :manage_workspace,
    :recover_content,
    :share_resource
  ]

  # Granted only by workspace bindings: a binding on a Space or resource doesn't give them.
  @workspace_capabilities [
    :invite_members,
    :manage_groups,
    :manage_roles,
    :manage_apps,
    :manage_workspace,
    :browse_member_directory
  ]

  def all, do: @capabilities
  def content, do: @content_capabilities
  def workspace, do: @workspace_capabilities
  def owner, do: @owner_capabilities

  def bit(capability) when is_atom(capability), do: Map.fetch!(@bits, capability)

  def bit(capability) when is_binary(capability) do
    case Enum.find(@capabilities, &(Atom.to_string(&1) == capability)) do
      nil -> raise ArgumentError, "unknown capability #{inspect(capability)}"
      known -> bit(known)
    end
  end

  def mask(capabilities) when is_list(capabilities) do
    Enum.reduce(capabilities, 0, fn capability, mask -> mask ||| bit(capability) end)
  end

  def names(mask) when is_integer(mask) and mask >= 0 do
    Enum.filter(@capabilities, &((mask &&& bit(&1)) != 0))
  end

  def includes?(mask, capability) when is_integer(mask), do: (mask &&& bit(capability)) != 0

  def viewer_mask, do: mask([:view, :browse_member_directory])

  def editor_mask do
    mask([
      :view,
      :comment,
      :post,
      :create_child,
      :edit_content,
      :delete_content,
      :edit_own_message,
      :delete_own_message,
      :share_resource,
      :browse_member_directory
    ])
  end

  def space_admin_mask,
    do:
      mask(
        @content_capabilities ++
          [
            :manage_resource_permissions,
            :manage_space,
            :manage_space_members,
            :manage_space_roles
          ]
      )

  def personal_owner_mask, do: mask(@content_capabilities ++ [:manage_resource_permissions])
  def owner_mask, do: mask(@owner_capabilities)
end
