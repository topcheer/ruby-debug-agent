module DebugAgent
  register_tool('get_rails_routes',
                'List all Rails routes: verb, path, controller#action ' \
                '(requires Rails.application.routes)') do
    unless defined?(::Rails) && defined?(::ActionDispatch)
      return { error: 'Rails is not loaded (Rails::Application not found)' }
    end

    routes_set = ::Rails.application.routes.routes

    routes = routes_set.map do |route|
      # RouteWrapper is the API behind `rails routes`: verb is always a String
      # and internal? exists on every Rails version (Journey::Route changed both).
      wrapper = DebugAgent.wrap_rails_route(route)
      {
        name: wrapper.name,
        verb: DebugAgent.route_verb(wrapper),
        path: DebugAgent.rails_route_path(wrapper),
        controller: DebugAgent.rails_route_target(wrapper, :controller),
        action: DebugAgent.rails_route_target(wrapper, :action),
        internal: wrapper.respond_to?(:internal?) ? wrapper.internal? : false
      }
    end

    {
      total: routes.size,
      routes: routes
    }
  rescue => e
    { error: e.message }
  end

  RAILS_DB_TIMEOUT_SECONDS = 10.0

  register_tool('get_rails_models',
                'List ActiveRecord models: class name, table name, columns ' \
                '(iterates ActiveRecord::Base.descendants)') do
    unless defined?(::ActiveRecord)
      return { error: 'ActiveRecord is not loaded (ActiveRecord::Base not found)' }
    end

    ctx = ToolTimeout.current_context
    models = ToolTimeout.run_io(RAILS_DB_TIMEOUT_SECONDS, label: 'ActiveRecord models inspection') do
      ::ActiveRecord::Base.descendants.map do |model|
        break [] if ctx&.cancelled?

        inspect_model = lambda do
          columns =
            begin
              if model.table_exists?
                model.columns.map do |col|
                  {
                    name: col.name,
                    type: col.sql_type_metadata&.type.to_s,
                    sql_type: col.sql_type_metadata&.sql_type.to_s,
                    null: col.null,
                    default: col.default,
                    primary: col.name == model.primary_key
                  }
                end
              else
                []
              end
            rescue => e
              [{ error: e.message }]
            end

          table_name = begin
            model.table_name
          rescue
            nil
          end

          table_exists = begin
            model.table_exists?
          rescue
            false
          end

          {
            class_name: model.name,
            table_name: table_name,
            table_exists: table_exists,
            column_count: columns.size,
            columns: columns
          }
        end

        pool =
          if model.respond_to?(:connection_pool)
            model.connection_pool
          elsif ::ActiveRecord::Base.respond_to?(:connection_pool)
            ::ActiveRecord::Base.connection_pool
          end

        # table_exists? / columns use the thread's connection, which only
        # with_connection returns; without a pool the model is listed without
        # column information instead of pinning a connection to this thread.
        if pool && pool.respond_to?(:with_connection)
          pool.with_connection { inspect_model.call }
        else
          next {
            class_name: model.name,
            table_name: (model.table_name rescue nil),
            table_exists: false,
            column_count: 0,
            columns: [],
            note: 'no ActiveRecord connection pool available; columns were not inspected'
          }
        end
      end
    end

    {
      total: models.size,
      models: models.sort_by { |m| m[:class_name].to_s }
    }
  rescue => e
    { error: e.message }
  end

  register_tool('get_rails_schema',
                'Get ActiveRecord schema cache: table names and column definitions ' \
                '(uses ActiveRecord::Base.connection.tables)') do
    unless defined?(::ActiveRecord)
      return { error: 'ActiveRecord is not loaded (ActiveRecord::Base not found)' }
    end

    ctx = ToolTimeout.current_context
    inspect_schema = lambda do |connection|
      tables = connection.tables

      tables.map do |table|
        break [] if ctx&.cancelled?

        columns =
          begin
            connection.columns(table).map do |col|
              {
                name: col.name,
                type: col.sql_type_metadata&.type.to_s,
                sql_type: col.sql_type_metadata&.sql_type.to_s,
                null: col.null,
                default: col.default
              }
            end
          rescue => e
            [{ error: e.message }]
          end

        {
          table: table,
          column_count: columns.size,
          columns: columns
        }
      end
    end

    # The schema is read through the pool's with_connection so the connection is
    # returned afterwards; Base.connection would pin it to the worker thread.
    unless ::ActiveRecord::Base.respond_to?(:connection_pool)
      return { error: 'ActiveRecord schema inspection needs ActiveRecord::Base.connection_pool (with_connection) so the connection is returned' }
    end

    schema = ToolTimeout.run_io(RAILS_DB_TIMEOUT_SECONDS, label: 'ActiveRecord schema inspection') do
      ::ActiveRecord::Base.connection_pool.with_connection(&inspect_schema)
    end

    {
      total_tables: schema.size,
      tables: schema
    }
  rescue => e
    { error: e.message }
  end
end
