# frozen_string_literal: true
# takeoff_mvp/loader.rb — main plugin
# Features:
# - Per-entity multi-assign line items (code/name/measure/unit/factor/notes)
# - Transform-aware area & length; solid volume; CSV export
# - Simple UI via menu & toolbar (HtmlDialog can be added later)

module TakeoffMVP
  EXTENSION_NAME = 'Takeoff MVP'.freeze
  DKEY           = 'Takeoff'.freeze # AttributeDictionary name

  # ------------------------------
  # Utilities
  # ------------------------------
  module Util
    module_function

    def entities_of(entity)
      case entity
      when Sketchup::Model
        entity.entities
      when Sketchup::Group, Sketchup::ComponentInstance
        entity.definition.entities
      else
        nil
      end
    end

    # Depth-first traversal that carries an accumulated transform.
    # For each yielded (ent, xf), xf transforms the entity's local geometry to model space.
    def each_entity_with_xform(root, xform = Geom::Transformation.new, &block)
      stack = [[root, xform]]
      seen  = {}
      while (pair = stack.pop)
        ent, xf = pair
        next unless ent&.valid?
        next if seen[ent.object_id]
        seen[ent.object_id] = true

        block.call(ent, xf)

        ents = entities_of(ent)
        next unless ents

        # Compute the transform that children should receive:
        next_xf =
          case ent
          when Sketchup::Group, Sketchup::ComponentInstance
            xf * ent.transformation
          else
            xf
          end

        ents.each do |child|
          next unless child.is_a?(Sketchup::Group) ||
                      child.is_a?(Sketchup::ComponentInstance) ||
                      child.is_a?(Sketchup::Face) ||
                      child.is_a?(Sketchup::Edge)
          stack << [child, next_xf]
        end
      end
    end

    # ----- Attribute storage (JSON array under items_json)
    def items_for(entity)
      dict = entity.attribute_dictionary(DKEY, false)
      return [] unless dict
      raw = dict['items_json']
      return [] unless raw.is_a?(String) && !raw.empty?
      JSON.parse(raw, symbolize_names: true)
    rescue JSON::ParserError
      []
    end

    def set_items(entity, arr)
      dict = entity.attribute_dictionary(DKEY, true)
      dict['items_json'] = JSON.generate(arr)
    end

    def add_item(entity, item_hash)
      arr = items_for(entity)
      arr << item_hash
      set_items(entity, arr)
    end

    # ----- Geometry primitives
    def face_area(face, xform, only_material: nil, front_only: false)
      return 0.0 unless face.valid?
      if only_material
        mat = face.material&.display_name
        return 0.0 unless mat && mat == only_material
      end
      # area(transform) returns sq inches in model's internal units
      # NOTE: counts outer - inner loops consistently with Entity Info.
      a = face.area(xform).to_f
      # Optional: front_only could be applied by checking face.normal against transform if needed.
      a
    end

    def edge_length(edge, xform, only_material: nil)
      return 0.0 unless edge.valid?
      if only_material
        mat = edge.material&.display_name
        return 0.0 unless mat && mat == only_material
      end
      # No Edge#length(transform), so transform endpoints:
      p1 = edge.start.position.transform(xform)
      p2 = edge.end.position.transform(xform)
      p1.distance(p2).to_f
    end

    def entity_volume(entity)
      return 0.0 unless entity.respond_to?(:volume)
      v = entity.volume
      v.is_a?(Numeric) ? v.to_f : 0.0 # cubic inches
    end

    # ----- Units conversion helpers (API uses inches-based internal units)
    def to_unit(qty_raw, measure, unit_label)
      u = unit_label.to_s.strip.downcase
      case measure.to_sym
      when :length
        # raw inches → LF if requested
        return (u == 'lf' || u == 'ft') ? qty_raw / 12.0 : qty_raw
      when :area, :material_area
        # raw sq inches → SF if requested
        return (u == 'sf' || u == 'ft2' || u == 'ft^2') ? qty_raw / 144.0 : qty_raw
      when :volume
        # raw cubic inches → CF if requested
        return (u == 'cf' || u == 'ft3' || u == 'ft^3') ? qty_raw / 1728.0 : qty_raw
      else
        qty_raw
      end
    end
  end

  # ------------------------------
  # Quantifiers (stateless kernels)
  # ------------------------------
  module Quant
    module_function

    def area(entity, xform:, material: nil, front_only: false)
      case entity
      when Sketchup::Face
        Util.face_area(entity, xform, only_material: material, front_only: front_only)
      when Sketchup::Group, Sketchup::ComponentInstance
        sum = 0.0
        ents = entity.definition.entities
        xf   = xform * entity.transformation
        ents.grep(Sketchup::Face) do |f|
          sum += Util.face_area(f, xf, only_material: material, front_only: front_only)
        end
        sum
      when Sketchup::Model
        sum = 0.0
        entity.entities.grep(Sketchup::Face) do |f|
          sum += Util.face_area(f, xform, only_material: material, front_only: front_only)
        end
        sum
      else
        0.0
      end
    end

    def length(entity, xform:, material: nil)
      case entity
      when Sketchup::Edge
        Util.edge_length(entity, xform, only_material: material)
      when Sketchup::Group, Sketchup::ComponentInstance
        sum = 0.0
        ents = entity.definition.entities
        xf   = xform * entity.transformation
        ents.grep(Sketchup::Edge) do |e|
          sum += Util.edge_length(e, xf, only_material: material)
        end
        sum
      when Sketchup::Model
        sum = 0.0
        entity.entities.grep(Sketchup::Edge) do |e|
          sum += Util.edge_length(e, xform, only_material: material)
        end
        sum
      else
        0.0
      end
    end

    def volume(entity, xform:)
      case entity
      when Sketchup::Group, Sketchup::ComponentInstance
        v = Util.entity_volume(entity) # already considers instance scaling
        return v if v > 0.0
        # Fallback: sum child solid volumes (their .volume includes their own transforms)
        sum = 0.0
        entity.definition.entities.each do |e|
          next unless e.is_a?(Sketchup::Group) || e.is_a?(Sketchup::ComponentInstance)
          sum += Util.entity_volume(e)
        end
        sum
      when Sketchup::Model
        sum = 0.0
        entity.entities.each do |e|
          next unless e.is_a?(Sketchup::Group) || e.is_a?(Sketchup::ComponentInstance)
          sum += Util.entity_volume(e)
        end
        sum
      else
        0.0
      end
    end

    def count(_entity) = 1.0
  end

  # ------------------------------
  # Aggregation
  # ------------------------------
  class Aggregator
    Result = Struct.new(:code, :name, :measure, :unit, :qty, :notes, keyword_init: true)

    def initialize
      @rows = Hash.new { |h,k| h[k] = 0.0 }
      @meta = {}
    end

    def add_row(key, qty, meta)
      @rows[key] += qty
      @meta[key] = meta
    end

    def rows
      @rows.map do |k, qty|
        meta = @meta[k]
        Result.new(**meta.merge(qty: qty))
      end
    end
  end

  # ------------------------------
  # Export (CSV)
  # ------------------------------
  module Export
    HEADERS = %w[Code Name Measure Unit Quantity Notes].freeze
    module_function

    def to_csv(rows)
      CSV.generate do |csv|
        csv << HEADERS
        rows.each { |r| csv << [r.code, r.name, r.measure, r.unit, r.qty, r.notes] }
      end
    end

    def save_panel(default = 'takeoff.csv', rows:)
      path = UI.savepanel('Export CSV', '', default)
      return unless path
      File.write(path, to_csv(rows))
      UI.messagebox("Exported #{rows.size} rows to:\n#{path}")
    end
  end

  # ------------------------------
  # Commands (UI flow)
  # ------------------------------
  module Commands
    module_function

    # Quick-and-dirty Assign dialog (replace with HtmlDialog later)
    def assign_dialog
      model = Sketchup.active_model
      sel = model.selection
      return UI.messagebox('Select entities first.') if sel.empty?

      prompts  = ['Item name:', 'Measure (area|length|volume|count|material_area):', 'Factor:', 'Unit label (sf, lf, cf, ea):', 'Code:', 'Notes (e.g., material name):']
      defaults = ['Unnamed', 'area', '1.0', 'sf', '', '']
      values   = UI.inputbox(prompts, defaults, 'Assign Line Item')
      return unless values

      name, measure, factor, unit, code, notes = values
      item = {
        code:    code.to_s,
        name:    name.to_s,
        measure: measure.to_s.downcase.to_sym,
        factor:  factor.to_f,
        unit:    unit.to_s,
        notes:   notes.to_s
      }

      model.start_operation('Assign Takeoff', true)
      sel.each { |e| Util.add_item(e, item) }
      model.commit_operation
      UI.messagebox("Assigned #{sel.length} entities to #{name} (#{item[:measure]} × #{item[:factor]} #{item[:unit]}).")
    end

    # Compute totals → preview → CSV
    def preview_and_export
      model = Sketchup.active_model
      aggr  = Aggregator.new

      Util.each_entity_with_xform(model, Geom::Transformation.new) do |ent, xf|
        next unless ent.valid?
        Util.items_for(ent).each do |item|
          measure = item[:measure].to_sym
          # raw qty in SketchUp internal units (inches-based)
          raw =
            case measure
            when :area
              Quant.area(ent, xform: xf, material: nil)
            when :material_area
              mat = item[:notes].to_s
              Quant.area(ent, xform: xf, material: mat)
            when :length
              Quant.length(ent, xform: xf, material: nil)
            when :volume
              Quant.volume(ent, xform: xf)
            when :count
              Quant.count(ent)
            else
              0.0
            end

          # Convert to requested unit label (sf/lf/cf) and apply factor
          qty = Util.to_unit(raw, measure, item[:unit])
          qty *= item[:factor].to_f

          key = [item[:code], item[:name], measure, item[:unit], item[:notes]]
          aggr.add_row(key, qty, {
            code: item[:code], name: item[:name],
            measure: measure, unit: item[:unit], notes: item[:notes]
          })
        end
      end

      rows = aggr.rows
      if rows.empty?
        UI.messagebox('No takeoff rows found. Use “Assign to Line Item…” first.')
        return
      end

      # Quick preview (first 12)
      preview = rows.first(12).map { |r| "#{r.name} (#{r.measure}) = #{r.qty.round(3)} #{r.unit}" }.join("\n")
      UI.messagebox("Preview (first 12):\n#{preview}")

      Export.save_panel(rows: rows)
    end
  end

  # ------------------------------
  # Registration (menu + toolbar)
  # ------------------------------
  unless @loaded
    @loaded = true
    require 'json'
    require 'csv'

    menu = UI.menu('Plugins')
    submenu = menu.add_submenu(EXTENSION_NAME)
    submenu.add_item('Assign to Line Item…') { Commands.assign_dialog }
    submenu.add_item('Preview & Export CSV…') { Commands.preview_and_export }

    tb = UI::Toolbar.new(EXTENSION_NAME)
    tb.add_item(UI::Command.new('Assign') { Commands.assign_dialog })
    tb.add_item(UI::Command.new('Export') { Commands.preview_and_export })
    tb.show
  end
end
