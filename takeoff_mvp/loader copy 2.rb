# frozen_string_literal: true
# takeoff_mvp/loader.rb — main plugin with line-item indexing & modify/select
module TakeoffMVP
  EXTENSION_NAME = 'Takeoff MVP'.freeze
  DKEY           = 'Takeoff'.freeze        # per-entity attributes
  MDKEY          = 'Takeoff_Model'.freeze  # model-level attributes (index)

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

    # Accumulated transform walker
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

    # -------- Attribute storage on entities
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

    # -------- Geometry primitives
    def face_area(face, xform, only_material: nil)
      return 0.0 unless face.valid?
      if only_material
        mat = face.material&.display_name
        return 0.0 unless mat && mat == only_material
      end
      face.area(xform).to_f # sq in
    end

    def edge_length(edge, xform, only_material: nil)
      return 0.0 unless edge.valid?
      if only_material
        mat = edge.material&.display_name
        return 0.0 unless mat && mat == only_material
      end
      p1 = edge.start.position.transform(xform)
      p2 = edge.end.position.transform(xform)
      p1.distance(p2).to_f # inches
    end

    def entity_volume(entity)
      return 0.0 unless entity.respond_to?(:volume)
      v = entity.volume
      v.is_a?(Numeric) ? v.to_f : 0.0 # cubic inches
    end

    # -------- Units conversion
    def to_unit(qty_raw, measure, unit_label)
      u = unit_label.to_s.strip.downcase
      case measure.to_sym
      when :length  then %w[lf ft].include?(u)  ? qty_raw / 12.0   : qty_raw
      when :area    then %w[sf ft2 ft^2].include?(u) ? qty_raw / 144.0  : qty_raw
      when :volume  then %w[cf ft3 ft^3].include?(u) ? qty_raw / 1728.0 : qty_raw
      else qty_raw
      end
    end

    # -------- IDs
    def uid
      # Simple, dependency-free unique id
      "li_" + (Time.now.to_f * 1000).to_i.to_s(36) + "_" + rand(36**6).to_s(36)
    end

    def pid(entity)
      entity.respond_to?(:persistent_id) ? entity.persistent_id : entity.object_id
    end
  end

  # ------------------------------
  # Model-level registry: item_id -> [persistent_ids]
  # ------------------------------
  module Registry
    module_function

    def read_index(model)
      raw = model.get_attribute(MDKEY, 'index_json')
      return {} unless raw.is_a?(String) && !raw.empty?
      JSON.parse(raw)
    rescue JSON::ParserError
      {}
    end

    def write_index(model, hash)
      model.set_attribute(MDKEY, 'index_json', JSON.generate(hash))
    end

    def add_link(model, item_id, pid)
      idx = read_index(model)
      arr = idx[item_id] || []
      unless arr.include?(pid)
        arr << pid
        idx[item_id] = arr
        write_index(model, idx)
      end
    end

    def remove_link(model, item_id, pid)
      idx = read_index(model)
      return unless idx[item_id]
      idx[item_id].delete(pid)
      idx.delete(item_id) if idx[item_id].empty?
      write_index(model, idx)
    end

    def pids_for_item(model, item_id)
      (read_index(model)[item_id] || []).dup
    end

    def all_items(model)
      # Scan the model once to collect (item_id => representative item hash)
      seen = {}
      Util.each_entity_with_xform(model) do |ent, _|
        Util.items_for(ent).each do |it|
          iid = it[:item_id]
          next unless iid
          seen[iid] ||= it
        end
      end
      seen
    end

    def ensure_index(model)
      # Rebuild index from scratch (handy if something drifted)
      idx = {}
      Util.each_entity_with_xform(model) do |ent, _|
        pid = Util.pid(ent)
        Util.items_for(ent).each do |it|
          iid = it[:item_id]
          next unless iid
          (idx[iid] ||= []) << pid
        end
      end
      write_index(model, idx)
    end

    def update_item_fields(model, item_id, new_fields)
      # Write new fields into every entity that carries this item_id
      pids_for_item(model, item_id).each do |pid|
        ent = model.find_entity_by_persistent_id(pid) rescue nil
        next unless ent&.valid?
        items = Util.items_for(ent)
        changed = false
        items.map! do |it|
          if it[:item_id] == item_id
            changed = true
            it.merge(new_fields)
          else
            it
          end
        end
        Util.set_items(ent, items) if changed
      end
    end
  end

  # ------------------------------
  # Quantifiers (transform-aware)
  # ------------------------------
  module Quant
    module_function

    def area(entity, xform:, material: nil)
      case entity
      when Sketchup::Face
        Util.face_area(entity, xform, only_material: material)
      when Sketchup::Group, Sketchup::ComponentInstance
        sum = 0.0
        xf  = xform * entity.transformation
        entity.definition.entities.grep(Sketchup::Face) { |f| sum += Util.face_area(f, xf, only_material: material) }
        sum
      when Sketchup::Model
        sum = 0.0
        entity.entities.grep(Sketchup::Face) { |f| sum += Util.face_area(f, xform, only_material: material) }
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
        xf  = xform * entity.transformation
        entity.definition.entities.grep(Sketchup::Edge) { |e| sum += Util.edge_length(e, xf, only_material: material) }
        sum
      when Sketchup::Model
        sum = 0.0
        entity.entities.grep(Sketchup::Edge) { |e| sum += Util.edge_length(e, xform, only_material: material) }
        sum
      else
        0.0
      end
    end

    def volume(entity, xform:)
      case entity
      when Sketchup::Group, Sketchup::ComponentInstance
        v = Util.entity_volume(entity) # includes instance scaling
        return v if v > 0.0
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
    Result = Struct.new(:item_id, :code, :name, :measure, :unit, :qty, :notes, keyword_init: true)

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
    HEADERS = %w[ItemID Code Name Measure Unit Quantity Notes].freeze
    module_function

    def to_csv(rows)
      CSV.generate do |csv|
        csv << HEADERS
        rows.each { |r| csv << [r.item_id, r.code, r.name, r.measure, r.unit, r.qty, r.notes] }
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
  # Commands (Assign / Export / Select / Modify)
  # ------------------------------
  module Commands
    module_function

    def assign_dialog
      model = Sketchup.active_model
      sel = model.selection
      return UI.messagebox('Select entities first.') if sel.empty?

      prompts  = ['Item name:', 'Measure (area|length|volume|count|material_area):', 'Factor:', 'Unit (sf, lf, cf, ea):', 'Code:', 'Notes (e.g., material):']
      defaults = ['Unnamed', 'area', '1.0', 'sf', '', '']
      values   = UI.inputbox(prompts, defaults, 'Assign Line Item')
      return unless values

      name, measure, factor, unit, code, notes = values
      item_id = Util.uid
      item = {
        item_id: item_id,
        code:    code.to_s,
        name:    name.to_s,
        measure: measure.to_s.downcase.to_sym,
        factor:  factor.to_f,
        unit:    unit.to_s,
        notes:   notes.to_s
      }

      model.start_operation('Assign Takeoff', true)
      sel.each do |e|
        Util.add_item(e, item)
        Registry.add_link(model, item_id, Util.pid(e))
      end
      model.commit_operation
      UI.messagebox("Assigned #{sel.length} entities to #{name} (id: #{item_id}).")
    end

    def preview_and_export
      model = Sketchup.active_model
      aggr  = Aggregator.new

      Util.each_entity_with_xform(model, Geom::Transformation.new) do |ent, xf|
        next unless ent.valid?
        Util.items_for(ent).each do |item|
          measure = item[:measure].to_sym
          raw =
            case measure
            when :area         then Quant.area(ent, xform: xf, material: nil)
            when :material_area
              Quant.area(ent, xform: xf, material: item[:notes].to_s)
            when :length       then Quant.length(ent, xform: xf, material: nil)
            when :volume       then Quant.volume(ent, xform: xf)
            when :count        then Quant.count(ent)
            else 0.0
            end
          qty = Util.to_unit(raw, measure, item[:unit]) * item[:factor].to_f
          key = [item[:item_id], item[:code], item[:name], measure, item[:unit], item[:notes]]
          aggr.add_row(key, qty, {
            item_id: item[:item_id], code: item[:code], name: item[:name],
            measure: measure, unit: item[:unit], notes: item[:notes]
          })
        end
      end

      rows = aggr.rows
      if rows.empty?
        UI.messagebox('No takeoff rows. Use “Assign to Line Item…” first.')
        return
      end
      preview = rows.first(12).map { |r| "#{r.name} [#{r.item_id}] = #{r.qty.round(3)} #{r.unit}" }.join("\n")
      UI.messagebox("Preview (first 12):\n#{preview}")
      Export.save_panel(rows: rows)
    end

    # NEW: Select all entities that contribute to a given line item
    def select_by_line_item
      model = Sketchup.active_model
      all = Registry.all_items(model)
      if all.empty?
        UI.messagebox('No line items found in this model.')
        return
      end
      # Build a simple pick list "Name [Code] — id"
      labels = all.map { |iid, it| "#{it[:name]} [#{it[:code]}] — #{iid}" }
      choice = UI.inputbox(['Pick a line item (copy the id):', 'Or paste item id:'],
                           [labels.first, ''], 'Select Entities for Line Item')
      return unless choice
      label, pasted = choice
      item_id = pasted.to_s.strip
      if item_id.empty?
        # extract id from label tail after em dash
        item_id = label.split('—').last.strip rescue ''
      end
      return UI.messagebox('No item id provided.') if item_id.empty?

      pids = Registry.pids_for_item(model, item_id)
      if pids.empty?
        UI.messagebox("No entities registered for item id #{item_id}.")
        return
      end
      ents = pids.map { |pid| model.find_entity_by_persistent_id(pid) rescue nil }.compact.select(&:valid?)
      if ents.empty?
        UI.messagebox("No live entities found for item id #{item_id}. Rebuilding index.")
        Registry.ensure_index(model)
        return
      end
      sel = model.selection
      sel.clear
      ents.each { |e| sel.add(e) }
      UI.messagebox("Selected #{ents.size} entities for item id #{item_id}.")
    end

    # NEW: Modify a line item (propagates changes to all associated entities)
    def modify_line_item
      model = Sketchup.active_model
      all = Registry.all_items(model)
      if all.empty?
        UI.messagebox('No line items found.')
        return
      end
      labels = all.map { |iid, it| "#{it[:name]} [#{it[:code]}] — #{iid}" }
      choice = UI.inputbox(['Pick a line item (or paste id):', 'Item id:'],
                           [labels.first, ''], 'Modify Line Item')
      return unless choice
      _, item_id = choice
      item_id = item_id.to_s.strip
      if item_id.empty?
        item_id = (labels.first.split('—').last.strip rescue '')
      end
      it = all[item_id]
      return UI.messagebox('Invalid item id.') unless it

      prompts  = ['Name:', 'Measure:', 'Factor:', 'Unit:', 'Code:', 'Notes:']
      defaults = [it[:name], it[:measure].to_s, it[:factor].to_s, it[:unit], it[:code], it[:notes]]
      values   = UI.inputbox(prompts, defaults, "Modify Line Item #{item_id}")
      return unless values
      name, measure, factor, unit, code, notes = values
      new_fields = {
        name: name.to_s,
        measure: measure.to_s.downcase.to_sym,
        factor: factor.to_f,
        unit: unit.to_s,
        code: code.to_s,
        notes: notes.to_s
      }

      model.start_operation('Modify Line Item', true)
      Registry.update_item_fields(model, item_id, new_fields)
      model.commit_operation
      UI.messagebox("Updated line item #{item_id}.")
    end
  end

  # ------------------------------
  # Registration
  # ------------------------------
  unless @loaded
    @loaded = true
    require 'json'
    require 'csv'

    menu = UI.menu('Plugins').add_submenu(EXTENSION_NAME)
    menu.add_item('Assign to Line Item…')        { Commands.assign_dialog }
    menu.add_item('Preview & Export CSV…')       { Commands.preview_and_export }
    menu.add_separator
    menu.add_item('Select Entities by Line Item…'){ Commands.select_by_line_item }
    menu.add_item('Modify Line Item…')           { Commands.modify_line_item }

    tb = UI::Toolbar.new(EXTENSION_NAME)
    tb.add_item(UI::Command.new('Assign'){ Commands.assign_dialog })
    tb.add_item(UI::Command.new('Export'){ Commands.preview_and_export })
    tb.add_item(UI::Command.new('Select'){ Commands.select_by_line_item })
    tb.add_item(UI::Command.new('Modify'){ Commands.modify_line_item })
    tb.show
  end
end
