require "mittens"

module ActiveSearch
  module StoreAdapters
    class MysqlSharded < Mysql
      module Stemming
        STEMMER = Mittens::Stemmer.new

        # Matches MySQL's default InnoDB FULLTEXT configuration (innodb_ft_min_token_size=3,
        # innodb_ft_max_token_size=84, and INFORMATION_SCHEMA.INNODB_FT_DEFAULT_STOPWORD).
        INNODB_FT_MIN_TOKEN_SIZE = 3
        INNODB_FT_MAX_TOKEN_SIZE = 84
        INNODB_FT_STOPWORDS = %w[
          a about an are as at be by com de en for from how i in is it la of on or
          that the this to und was what when where who will with www
        ].to_set.freeze

        private
          def stem_document_data(document)
            data = document.data.dup
            data[:account_key] = "account#{data[:account_id]}" if data[:account_id]
            document.definition.search_fields.each do |field|
              data[field] = stem(data[field].to_s) if data[field].present?
            end
            data
          end

          def parse_search_terms(query)
            query.to_s.scan(/"([^"]*)"|([^\s"]+)/).each_with_object([]) do |(phrase, word), terms|
              if phrase
                words = stem_tokens(phrase).reject(&:blank?)
                next if words.empty?

                tokens = indexable_tokens(words)
                next if tokens.empty?

                type = words.one? ? :word : :phrase
                terms << { type: type, text: words.join(" "), tokens: tokens }
              else
                stem_tokens(word).reject(&:blank?).each do |stemmed|
                  tokens = indexable_tokens([ stemmed ])
                  terms << { type: :word, text: stemmed, tokens: tokens } if tokens.any?
                end
              end
            end
          end

          def boolean_query_for(terms, routing, dominant_account: false)
            account_token = "+account#{routing}"
            user_expr =
              if terms.one?
                terms.first[:tokens].map { |token| "+#{token}" }.join(" ")
              else
                parts = terms.map do |term|
                  if term[:tokens].one?
                    term[:tokens].first
                  else
                    "(#{term[:tokens].map { |token| "+#{token}" }.join(' ')})"
                  end
                end
                "+(#{parts.join(' ')})"
              end

            if dominant_account
              "#{user_expr} #{account_token}"
            else
              "#{account_token} #{user_expr}"
            end
          end

          def indexable_tokens(words)
            words
              .select { |word| word.length.between?(INNODB_FT_MIN_TOKEN_SIZE, INNODB_FT_MAX_TOKEN_SIZE) && !INNODB_FT_STOPWORDS.include?(word) }
              .uniq
              .sort_by { |word| -word.length }
          end

          def stem(value)
            if value.present?
              stem_tokens(value).join(" ")
            else
              value
            end
          end

          # The one definition of an index token: documents, queries and highlighting
          # must all tokenise the same way or a mark lands where MySQL did not match.
          def stem_tokens(value)
            value.to_s.gsub(/[^\w\s]/, " ").split(/\s+/).map { |word| STEMMER.stem(word.downcase) }
          end
      end
    end
  end
end
