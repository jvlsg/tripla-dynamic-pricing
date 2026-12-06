class Calculation < ApplicationRecord
  FRESH_FOR = 5.minutes

  belongs_to :combination

  validates :rate, presence: true
  validates :calculated_at, presence: true

  before_validation :assign_expires_at

  def self.current(at = Time.current)
    where(arel_table[:expires_at].gt(at)).order(calculated_at: :desc, id: :desc).first
  end

  private

  def assign_expires_at
    return if calculated_at.blank?

    self.expires_at = calculated_at + FRESH_FOR
  end
end
