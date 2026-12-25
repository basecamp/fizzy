# An attachment can be assigned a blob's signed_id, as the API takes one from a direct upload for a
# card's image or a user's avatar. A value the attachment can't take is the client's mistake, so it
# fails validation on that attribute, and the request is refused as 422, rather than raising past
# the controller as a 500:
#
# - a signed_id that doesn't verify (another value pasted in its place, such as an upload's
#   attachable_sgid, or a mangled string);
# - one for a direct upload whose file was never uploaded;
# - one for a blob the attachment itself refuses (active_storage_no_reuse.rb: another account's
#   blob, or one already attached in a tracked context). Checked here, before the record saves,
#   since the attachment is otherwise saved after it, where a refusal raises instead.
#
# The checks are as before: nothing unverified or refused is attached, and the record keeps the
# attachment it had.
module VerifiedSignedIds
  extend ActiveSupport::Concern

  included do
    class_attribute :signed_id_attachment_names, default: []
    validate :signed_ids_verified
  end

  class_methods do
    def verifies_signed_ids_for(*names)
      self.signed_id_attachment_names += names

      names.each do |name|
        define_method :"#{name}=" do |attachable|
          unverified_signed_ids.delete(name)
          super(attachable)
        rescue ActiveSupport::MessageVerifier::InvalidSignature, ActiveStorage::FileNotFoundError
          unverified_signed_ids << name
        end
      end
    end
  end

  private
    def unverified_signed_ids
      @unverified_signed_ids ||= Set.new
    end

    def signed_ids_verified
      signed_id_attachment_names.each do |name|
        if unverified_signed_ids.include?(name)
          errors.add name, "must be a file, or the signed_id of an uploaded one"
        else
          refused_attachment_errors(name).each { |message| errors.add name, message }
        end
      end
    end

    def refused_attachment_errors(name)
      attachment = attachment_changes[name.to_s].try(:attachment)

      if attachment&.new_record? && attachment.invalid?(:create)
        attachment.errors.messages_for(:blob_id)
      else
        []
      end
    end
end
