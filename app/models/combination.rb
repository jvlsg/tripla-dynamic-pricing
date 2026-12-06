class Combination < ApplicationRecord
  PERIODS = %w[Summer Autumn Winter Spring].freeze
  HOTELS = %w[FloatingPointResort GitawayHotel RecursionRetreat].freeze
  ROOMS = %w[SingletonRoom BooleanTwin RestfulKing].freeze

  # The 36 Engine triples.
  module Catalog
    def self.rows
      @rows ||= Combination::PERIODS.product(Combination::HOTELS, Combination::ROOMS).map do |period, hotel, room|
        { period:, hotel:, room: }.freeze
      end.freeze
    end

    def self.seed!
      rows.each do |attrs|
        Combination.find_or_create_by!(attrs)
      end
    end
  end

  has_many :calculations, dependent: :destroy

  validates :hotel, :room, :period, presence: true
  validates :period, inclusion: { in: PERIODS }
  # We don't validate the hotel and room, as we assume they could come from a different source (e.g. a different Microservice)
  validates :hotel, uniqueness: { scope: %i[room period] }

  def current_calculation(at = Time.current)
    calculations.current(at)
  end
end
