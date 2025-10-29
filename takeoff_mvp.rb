# takeoff_mvp.rb  (registrar/loader)
require 'sketchup.rb'
require 'extensions.rb'
ext = SketchupExtension.new('Takeoff MVP', 'takeoff_mvp/loader')
ext.description = 'Assign line-items, compute quantities, export CSV.'
ext.version     = '0.1.0'
ext.creator     = 'You'
Sketchup.register_extension(ext, true)
