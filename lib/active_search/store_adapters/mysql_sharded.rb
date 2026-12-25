require "zlib"

module ActiveSearch
  module StoreAdapters
    class MysqlSharded < Mysql
      SHARD_COUNT = 16

      include Stemming, Highlighting

      # Absent fields are written as NULL: upsert leaves columns it is not given untouched.
      def write(index, document, routing: nil)
        model = model_for_shard(routing)
        data = stem_document_data(document)
        cleared = document.absent_fields.index_with(nil)
        attributes = index.source.storage_key(document.id).merge(cleared, data)
        attributes[:id] ||= ActiveRecord::Type::Uuid.generate
        update_columns = (data.keys + document.absent_fields).map(&:to_s)

        model.upsert(attributes, on_duplicate: Arel.sql(update_columns.map { |c| "#{c} = VALUES(#{c})" }.join(", ")))
      end

      # Capabilities does not inherit, so anything Mysql sets and we omit here silently
      # reverts to the gem's default. MysqlShardedTest holds this list against Mysql's.
      def capabilities
        @capabilities ||= Capabilities.new(
          index_creation: true,
          highlighting: true,
          highlight_snippet_units: [ :words ],
          highlight_per_field_markers: false,
          highlight_per_field_snippets: true,
          operator: false,
          max_result_window: options.fetch(:max_result_window, 10_000)
        )
      end

      private
        # Must match the FULLTEXT index exactly, or MATCH raises.
        FULLTEXT_COLUMNS = %w[account_key content title].freeze
        PHRASE_COLUMNS = %w[title content].freeze
        DOMINANT_ACCOUNT_MIN_ROWS = 50_000
        DOMINANT_ACCOUNT_CACHE_TTL = 1.hour

        # InnoDB's full-text phrase matcher loads full position lists for every word in a
        # phrase into heap memory regardless of +account<id> or selective sibling tokens.
        # Expand phrases into boolean +token matches (longest first) and verify exact
        # whole-word adjacency against the already-stemmed title/content columns in SQL.
        def apply_search(model, query_context, index, routing:)
          terms = parse_search_terms(query_context.query)
          return model.select(Arel.sql(id_select_sql(model, index)), "0 AS score").none if terms.empty?

          connection = model.connection
          table = connection.quote_table_name(model.table_name)
          boolean_expr = boolean_query_for(terms, routing, dominant_account: dominant_account?(model, routing))
          escaped = connection.quote(boolean_expr)
          match_cols = FULLTEXT_COLUMNS.map { |c| "#{table}.#{connection.quote_column_name(c)}" }.join(", ")
          match_expr = "MATCH(#{match_cols}) AGAINST(#{escaped} IN BOOLEAN MODE)"

          relation = model
            .select(Arel.sql(id_select_sql(model, index)), "#{match_expr} AS score")
            .where(Arel.sql(match_expr))

          if terms.any? { it[:type] == :phrase }
            relation = apply_phrase_filter(relation, model, terms)
          end

          relation
        end

        def apply_phrase_filter(relation, model, terms)
          table = model.arel_table
          predicates = terms.flat_map do |term|
            pattern = "% #{ActiveRecord::Base.sanitize_sql_like(term[:text])} %"
            PHRASE_COLUMNS.map do |column|
              padded = Arel::Nodes::NamedFunction.new("CONCAT", [
                Arel::Nodes.build_quoted(" "),
                Arel::Nodes::NamedFunction.new("COALESCE", [ table[column], Arel::Nodes.build_quoted("") ]),
                Arel::Nodes.build_quoted(" ")
              ])
              Arel::Nodes::Matches.new(padded, Arel::Nodes.build_quoted(pattern), Arel::Nodes.build_quoted("\\"))
            end
          end

          relation.where(predicates.reduce(:or))
        end

        # The +account<id> token narrows the full-text scan to one account inside the index,
        # rather than matching the whole shard and discarding after. InnoDB evaluates boolean
        # + terms left-to-right, so when one account holds at least half of a large shard,
        # placing the user's terms first avoids building a massive red-black tree for the
        # entire account while bounding worst-case common-word scans to the shard itself.
        # Isolation is always enforced by the account_id filter.
        def dominant_account?(model, routing)
          Rails.cache.fetch("active_search/dominant_account/#{routing}", expires_in: DOMINANT_ACCOUNT_CACHE_TTL) do
            if model.where(account_id: routing).offset(DOMINANT_ACCOUNT_MIN_ROWS).exists?
              shard_rows = model.connection.select_value(
                ActiveRecord::Base.sanitize_sql_array([
                  "SELECT table_rows FROM information_schema.tables WHERE table_schema = DATABASE() AND table_name = ?",
                  model.table_name
                ])
              ).to_i
              shard_rows > 0 && model.where(account_id: routing).count * 2 >= shard_rows
            else
              false
            end
          end
        end

        def model_for(index, routing: nil)
          model_for_shard(routing)
        end

        # Index-wide work spans all sixteen shards, which inherit this class and its pool.
        def connection_model_for(index)
          Search::Record
        end

        # A name rather than the model: the observation cache keys by this and outlives
        # the anonymous shard classes.
        def schema_domain(index, routing)
          model_for_shard(routing).table_name
        end

        def observe_for(index, domain)
          connection = connection_model_for(index).connection
          raise ActiveRecord::StatementInvalid, "#{domain} does not exist" unless index_present?(domain, connection)

          observe_tables(index, domain, connection)
        end

        def model_for_shard(routing)
          raise ArgumentError, "routing (account_id) required for sharded adapter" unless routing
          shard_id = Zlib.crc32(routing.to_s) % SHARD_COUNT
          shard_models[shard_id]
        end

        # Must keep Search::Record's connection pool: Account::Searchable deletes by filter
        # from before_destroy, and a separate pool would deadlock on the destroy's own rows.
        def shard_models
          @shard_models ||= SHARD_COUNT.times.map do |shard_id|
            Class.new(Search::Record) { self.table_name = "search_records_#{shard_id}" }
          end
        end
    end
  end
end
