# An attachment can be assigned a blob's signed_id, as the API takes one from a direct upload for a
# card's image or a user's avatar. One that doesn't verify (another value pasted in its place, such
# as an upload's attachable_sgid, or a mangled string) is the client's mistake, so it fails
# validation on that attribute, and the request is refused as 422, rather than raising past the
# controller as a 500.
#
# The signature is checked as before: nothing unverified is attached, and the record keeps the
# attachment it had.
module VerifiedSignedIds
  extend ActiveSupport::Concern

  included do
    validate :signed_ids_verified
  end

  class_methods do
    def verifies_signed_ids_for(*names)
      names.each do |name|
        define_method :"#{name}=" do |attachable|
          unverified_signed_ids.delete(name)
          super(attachable)
        rescue ActiveSupport::MessageVerifier::InvalidSignature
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
      unverified_signed_ids.each do |name|
        errors.add name, "must be a file, or the signed_id of an uploaded one"
      end
    end
end
