module ActionText
  module Extensions
    module RichText
      extend ActiveSupport::Concern

      included do
        # This overrides the default :embeds association!
        has_many_attached :embeds do |attachable|
          ::Attachments::VARIANTS.each do |variant_name, variant_options|
            attachable.variant variant_name, **variant_options, process: :immediately
          end
        end

        # Ahead of ActionText's own before_validation, which attaches the body's blobs as embeds.
        before_validation :ensure_embeds_uploaded, prepend: true, if: -> { body.present? }
        validate :embeds_attachable, if: -> { body.present? }
      end

      # Delegate storage tracking to the parent record (Card, Comment, Board, etc.)
      def storage_tracked_record
        record.try(:storage_tracked_record)
      end

      def accessible_to?(user)
        record.try(:accessible_to?, user) || record.try(:publicly_accessible?)
      end

      def publicly_accessible?
        record.try(:publicly_accessible?)
      end

      private
        # The body's blobs are attached as embeds as it validates, and saved after the record. A blob
        # never uploaded raises as it's attached, and one the attachment refuses (another account's:
        # active_storage_no_reuse.rb) raises as it's saved. Each is the client's mistake, so it
        # fails validation instead, and nothing is saved. A blob already embedded here was checked
        # when it was attached, and stays, as the attach would keep it.
        #
        # Identifying a blob is the read its attach would make, which then skips it, since
        # body.attachables are the same records.
        def ensure_embeds_uploaded
          body.attachables.grep(ActiveStorage::Blob).each(&:identify_without_saving)
        rescue ActiveStorage::FileNotFoundError
          errors.add :embeds, "must be uploaded files"
          throw :abort
        end

        def embeds_attachable
          body.attachables.grep(ActiveStorage::Blob).uniq.each do |blob|
            unless embeds_attachments.any? { it.blob_id == blob.id }
              attachment = ActiveStorage::Attachment.new(record: self, name: "embeds", blob: blob)
              attachment.errors.messages_for(:blob_id).each { |message| errors.add :embeds, message } if attachment.invalid?(:create)
            end
          end
        end
    end
  end
end

ActiveSupport.on_load(:action_text_rich_text) do
  include ActionText::Extensions::RichText
end
